#import "QIAppDelegate.h"
#import "QIGeometry.h"
#import "QIStore.h"
#import "QIPanelView.h"
#import "QIKeychain.h"
#import "QILaunchAtLogin.h"
#import "QIStatusWindow.h"
#import "QIQoderWeb.h"
#import "QIQoderSSO.h"
#import "QIQoderIntlWeb.h"

#pragma mark - Hover sensor view

@interface QIHoverView : NSView
@property (nonatomic, weak) id owner;
@end
@implementation QIHoverView
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *a in self.trackingAreas) [self removeTrackingArea:a];
    NSTrackingArea *a = [[NSTrackingArea alloc] initWithRect:self.bounds
        options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect)
          owner:self userInfo:nil];
    [self addTrackingArea:a];
}
- (void)mouseEntered:(NSEvent *)event {
    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wundeclared-selector"
    [self.owner performSelector:@selector(hoverDidEnter)];
    #pragma clang diagnostic pop
}
- (void)mouseExited:(NSEvent *)event {
    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wundeclared-selector"
    [self.owner performSelector:@selector(hoverDidExit)];
    #pragma clang diagnostic pop
}
@end

#pragma mark - App delegate

@interface QIAppDelegate () <QIPanelViewDelegate, QIStatusWindowDelegate> {
    NSStatusItem *_statusItem;
    NSPanel *_panel;
    QIPanelView *_panelView;
    NSPanel *_hoverPanel;
    NSMenu *_contextMenu;
    NSMenuItem *_lockItem;

    BOOL _open;
    BOOL _pinned;         // 左键点开，不受 hover 收回影响
    BOOL _mouseInside;
    BOOL _locked;
    NSDate *_hoverSuppressUntil;  // v1.6.5：点面板内关闭后短暂抑制 hover 重新展开
    BOOL _refreshBusy;
    dispatch_source_t _timer;
    NSTimer *_spinTimer;
    // v1.7.7：TRAE 网页会话重新登录的一次性等待器（登录后自动恢复，用完即停）
    NSTimer *_traeWatchTimer;
    NSInteger _traeWatchTicks;
    BOOL _traeWatchBusy;
    // v1.7.8：失效态自动监视器 —— 只看板展开期间运行，15 秒轻量重试一次。
    // 覆盖「用户在浏览器登录完、但没回来点任何按钮」的场景。
    NSTimer *_traeAutoWatch;
    BOOL _traeAutoBusy;
    // v1.8.0：Qoder 官网会话登录续期的一次性等待器（登录完成后自动恢复，用完即停）
    NSTimer *_qoderWatchTimer;
    NSInteger _qoderWatchTicks;
    BOOL _qoderWatchBusy;
    // v1.8.15：Qoder 国际站（qoder-intl）登录续期等待器，用完即停
    NSTimer *_qoderIntlWatchTimer;
    NSInteger _qoderIntlWatchTicks;
    BOOL _qoderIntlWatchBusy;

    NSWindow *_settings;
    NSButton *_tokenSaveButton;
    NSPopUpButton *_themePop;   // 背景样式四选一
    NSTextField *_tokenField;
    NSTextField *_settingsNote;
    NSTextField *_cursorStatusLabel;

    NSTextField *_credentialStatus;
    NSTextField *_nodePathField;
}
@end

@implementation QIAppDelegate

#pragma mark Lifecycle

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    _locked = [ud boolForKey:QILockedKey];

    [self buildStatusItem];
    [self buildHoverSensor];
    [self buildContextMenu];
    if (!_locked) [self startTimer];
    [self updateStatusIcon];
    [self refreshNow];

    // 首次运行默认开启开机自启；之后以设置窗口里的开关为准。
    if (![ud boolForKey:@"QI.launchInitialized.v1"]) {
        [ud setBool:YES forKey:@"QI.launchInitialized.v1"];
        if (![QILaunchAtLogin isEnabled]) [QILaunchAtLogin setEnabled:YES error:NULL];
    }

    // v1.5.4：装进 /Applications，访达里能看见、双击能启动；运行时是
    // LSUIElement 菜单栏应用（无 Dock 图标）。状态小窗默认不创建，
    // 需要时从菜单栏右键「显示状态小窗…」唤出，避免常驻窗口抬高内存。
    [QIStatusWindow shared].delegate = self;
    if ([ud boolForKey:@"QI.showStatusWindowOnLaunch.v1"]) [[QIStatusWindow shared] show];

    // 屏幕参数变化（外接屏 / 分辨率 / 刘海机型切换）时重建窗口几何
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(screenDidChange:)
                                               name:NSApplicationDidChangeScreenParametersNotification
                                             object:nil];

    // v1.6.6：Qoder 官网会话失效后的按需短重试（最多 3 次、每次 60 秒）在后台
    // 自行恢复「下次到期」时，不经过 refreshNow 的 completion，需要单独重绘看板。
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(qoderRetryDidRefresh:)
                                               name:QIStoreDidRefreshNotification
                                             object:nil];
}

/// 从 /Applications 再次双击 / open 同一个 App 时唤出状态窗，
/// 不创建第二个实例、不弹默认文档窗口。LSUIElement 下无 Dock 图标，
/// 这个入口主要由「再次启动」与右键菜单触发。
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)flag;
    [[QIStatusWindow shared] show];
    return NO;
}

/// 菜单栏右键菜单里唯一的状态窗入口（没有 Dock 图标可点）。
- (void)showStatusWindow {
    [[QIStatusWindow shared] show];
}

- (void)statusWindowDidRequestPanel:(QIStatusWindow *)window {
    (void)window;
    _pinned = YES;
    [self openPanel];
}

- (void)statusWindowDidRequestSettings:(QIStatusWindow *)window {
    (void)window;
    [self openSettings];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    if (_timer) dispatch_source_cancel(_timer);
}

#pragma mark Status item: 18pt single dot

- (NSImage *)statusImage {
    QIState worst = QIStateOK;
    BOOL any = NO;
    for (QIProvider *p in [QIStore shared].activeProviders) {
        if (p.state == QIStateUnavailable || p.state == QIStatePending) continue;
        any = YES;
        // 缓存态按「注意」级别显示橙色，但不应盖过真正的告急状态。
        QIState s = (p.state == QIStateCached) ? QIStateWarning : p.state;
        if (s > worst) worst = s;
    }
    NSInteger slot = (_locked || !any) ? 0 :
                     (worst == QIStateCritical ? 3 :
                      worst == QIStateWarning ? 2 : 1);
    // v1.5.7：状态只有 4 种，缓存生成的 NSImage，避免每轮刷新都新建
    // image backing / CoreUI 缓存条目。
    static NSMutableDictionary<NSNumber *, NSImage *> *sStatusImageCache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ sStatusImageCache = [NSMutableDictionary dictionary]; });
    NSImage *cached = sStatusImageCache[@(slot)];
    if (cached) return cached;

    NSColor *c = _locked || !any ? QIInk3() : ({
        NSColor *x;
        switch (worst) {
            case QIStateCritical: x = QIRed(); break;
            case QIStateWarning: x = QIOrange(); break;
            default: x = QIBlue();
        }
        x;
    });
    NSImage *img = [NSImage imageWithSize:NSMakeSize(QIStatusWidth, QIStatusWidth)
                                  flipped:NO
                           drawingHandler:^BOOL(NSRect dst) {
        NSRect ring = NSMakeRect(3, 3, 12, 12);
        NSBezierPath *path = [NSBezierPath bezierPathWithOvalInRect:ring];
        [c setStroke];
        path.lineWidth = 1.5;
        if (_locked || !any) {
            CGFloat dash[2] = {2, 2};
            [path setLineDash:dash count:2 phase:0];
        }
        [path stroke];
        [c setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(6, 6, 6, 6)] fill];
        return YES;
    }];
    img.template = NO;
    sStatusImageCache[@(slot)] = img;
    return img;
}

- (void)updateStatusIcon {
    _statusItem.button.image = [self statusImage];
    _statusItem.button.toolTip = _locked ? @"AI 额度看板 · 已锁定静默" : @"AI 额度看板";
}

- (void)buildStatusItem {
    _statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:QIStatusWidth];
    _statusItem.button.imageScaling = NSImageScaleNone;
    _statusItem.button.imagePosition = NSImageOnly;
    _statusItem.button.bordered = NO;
    _statusItem.button.target = self;
    _statusItem.button.action = @selector(statusClicked:);
    [_statusItem.button sendActionOn:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)];
}

- (void)statusClicked:(id)sender {
    NSEvent *e = NSApp.currentEvent;
    if (e.type == NSEventTypeRightMouseDown) {
        [_lockItem setState:_locked ? NSControlStateValueOn : NSControlStateValueOff];
        [_contextMenu popUpMenuPositioningItem:nil
                                     atLocation:NSMakePoint(0, NSHeight(_statusItem.button.bounds) + 4)
                                         inView:_statusItem.button];
        return;
    }
    if (_locked) return;
    _pinned = !_pinned;
    if (_pinned) [self openPanel]; else [self closePanel];
}

#pragma mark Context menu: 5 real items

- (void)buildContextMenu {
    _contextMenu = [NSMenu new];
    NSMenuItem *refresh = [[NSMenuItem alloc] initWithTitle:@"立即获取最新值"
                                                      action:@selector(refreshLatest) keyEquivalent:@"r"];
    refresh.target = self;
    [_contextMenu addItem:refresh];
    NSMenuItem *settings = [[NSMenuItem alloc] initWithTitle:@"设置…"
                                                       action:@selector(openSettings) keyEquivalent:@","];
    settings.target = self;
    [_contextMenu addItem:settings];
    // v1.5.6：Chrome 主密钥一次授权后长期有效；仅重装 Chrome / 换 profile /
    // 改 Safe Storage 主密码导致失效时，用户可在这里自助恢复，无需重装 App。
    NSMenuItem *reauth = [[NSMenuItem alloc] initWithTitle:@"重新授权 Qoder 官网会话…"
                                                    action:@selector(reauthorizeQoderWeb) keyEquivalent:@""];
    reauth.target = self;
    [_contextMenu addItem:reauth];
    // v1.8.0：官网会话为一次性 7 天（阿里云 SSO 签发），无静默续期。
    // 点这一项用 Chrome 打开登录页并自动轮询，登录成功后看板自己恢复。
    NSMenuItem *qoderLogin = [[NSMenuItem alloc] initWithTitle:@"登录续期 Qoder 官网会话…"
                                                       action:@selector(reloginQoderWeb) keyEquivalent:@""];
    qoderLogin.target = self;
    [_contextMenu addItem:qoderLogin];
    // v1.7.7：TRAE CN 的网页会话由服务端吊销后本地无法自愈，必须借浏览器重新认证。
    // 点这一项会用 Chrome 打开官网并自动轮询，登录成功后看板自己恢复。
    NSMenuItem *traeLogin = [[NSMenuItem alloc] initWithTitle:@"重新登录 TRAE CN 会话…"
                                                       action:@selector(reloginTraeWeb) keyEquivalent:@""];
    traeLogin.target = self;
    [_contextMenu addItem:traeLogin];
    // v1.5.4：恢复 LSUIElement 后没有 Dock 图标，状态小窗改由这里唤出。
    NSMenuItem *status = [[NSMenuItem alloc] initWithTitle:@"显示状态小窗…"
                                                     action:@selector(showStatusWindow) keyEquivalent:@""];
    status.target = self;
    [_contextMenu addItem:status];
    [_contextMenu addItem:[NSMenuItem separatorItem]];
    _lockItem = [[NSMenuItem alloc] initWithTitle:@"锁定静默"
                                            action:@selector(toggleLock) keyEquivalent:@""];
    _lockItem.target = self;
    [_contextMenu addItem:_lockItem];
    [_contextMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"退出 QuotaIsland"
                                                   action:@selector(quitApp) keyEquivalent:@"q"];
    quit.target = self;
    [_contextMenu addItem:quit];
}

- (void)quitApp {
    [self closePanel];
    [NSApp terminate:nil];
}

- (NSArray<NSString *> *)contextMenuTitlesForProbe {
    if (!_contextMenu) [self buildContextMenu];
    NSMutableArray *titles = [NSMutableArray array];
    for (NSMenuItem *item in _contextMenu.itemArray) {
        if (item.title.length) [titles addObject:item.title];
    }
    return titles;
}

- (void)toggleLock {
    _locked = !_locked;
    [NSUserDefaults.standardUserDefaults setBool:_locked forKey:QILockedKey];
    if (_locked) {
        [self closePanel];
        _pinned = NO;
        if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
        _hoverPanel.ignoresMouseEvents = YES;
    } else {
        _hoverPanel.ignoresMouseEvents = NO;
        [self startTimer];
        [self refreshNow];
    }
    [self updateStatusIcon];
}

#pragma mark Panels

- (void)ensurePanel {
    // v1.5.7：面板窗口复用，不再每次展开都新建。旧实现 closePanel 只做
    // orderOut + 置 nil，窗口仍被 NSApp.windows 持有，每展开一次就多留一份
    // 840x360 @2x 的 Retina 后备存储；改为收起时压到 1x1，展开时由
    // relayoutPanel 恢复 frame，全程只有一个窗口对象。
    if (_panel) return;
    CGFloat w = QIWidthForCount([QIStore shared].activeProviders.count);
    NSRect frame = [QIGeometry panelFrameForScreen:NSScreen.mainScreen
                                             width:w height:QIPanelHeight];
    _panel = [[NSPanel alloc] initWithContentRect:frame
                                        styleMask:(NSWindowStyleMaskBorderless |
                                                   NSWindowStyleMaskNonactivatingPanel)
                                          backing:NSBackingStoreBuffered defer:NO];
    // 与设置窗口一致：禁止 AppKit 自动 release，避免二次释放野指针。
    _panel.releasedWhenClosed = NO;
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.hasShadow = NO;
    _panel.movable = NO;
    _panel.level = NSMainMenuWindowLevel + 3;
    _panel.collectionBehavior = (NSWindowCollectionBehaviorCanJoinAllSpaces |
                                 NSWindowCollectionBehaviorStationary |
                                 NSWindowCollectionBehaviorFullScreenAuxiliary |
                                 NSWindowCollectionBehaviorIgnoresCycle);
    _panel.hidesOnDeactivate = NO;
    _panel.acceptsMouseMovedEvents = NO;
    _panel.ignoresMouseEvents = NO;
    _panelView = [[QIPanelView alloc] initWithFrame:NSMakeRect(0, 0, NSWidth(frame), NSHeight(frame))];
    _panelView.delegate = self;
    _panel.contentView = _panelView;
    [_panelView reload];
}

- (void)buildHoverSensor {
    NSRect frame = [QIGeometry hoverFrameForScreen:NSScreen.mainScreen];
    _hoverPanel = [[NSPanel alloc] initWithContentRect:frame
                                             styleMask:(NSWindowStyleMaskBorderless |
                                                        NSWindowStyleMaskNonactivatingPanel)
                                               backing:NSBackingStoreBuffered defer:NO];
    _hoverPanel.opaque = NO;
    _hoverPanel.backgroundColor = NSColor.clearColor;
    _hoverPanel.hasShadow = NO;
    _hoverPanel.movable = NO;
    _hoverPanel.level = NSMainMenuWindowLevel + 2;
    _hoverPanel.collectionBehavior = (NSWindowCollectionBehaviorCanJoinAllSpaces |
                                      NSWindowCollectionBehaviorStationary |
                                      NSWindowCollectionBehaviorFullScreenAuxiliary |
                                      NSWindowCollectionBehaviorIgnoresCycle);
    _hoverPanel.hidesOnDeactivate = NO;
    QIHoverView *v = [[QIHoverView alloc] initWithFrame:NSMakeRect(0, 0, NSWidth(frame), NSHeight(frame))];
    v.owner = self;
    _hoverPanel.contentView = v;
    _hoverPanel.ignoresMouseEvents = _locked;
    [_hoverPanel orderFrontRegardless];
}

- (void)screenDidChange:(NSNotification *)note {
    CGFloat w = QIWidthForCount([QIStore shared].activeProviders.count);
    // v1.5.7：面板收起时保持 1x1 休眠态，不要因屏幕参数变化重新撑大。
    if (_panel && _open) [_panel setFrame:[QIGeometry panelFrameForScreen:NSScreen.mainScreen
                                                               width:w height:QIPanelHeight] display:YES];
    [_hoverPanel setFrame:[QIGeometry hoverFrameForScreen:NSScreen.mainScreen] display:YES];
}

- (void)relayoutPanel {
    if (!_panel) return;
    CGFloat w = QIWidthForCount([QIStore shared].activeProviders.count);
    [_panel setFrame:[QIGeometry panelFrameForScreen:NSScreen.mainScreen
                                               width:w height:QIPanelHeight] display:YES];
    // v1.5.7：从 1x1 休眠态恢复时，contentView 需显式归位，否则自绘内容
    // 会停留在被压缩后的尺寸上。
    [_panelView setFrame:NSMakeRect(0, 0, w, QIPanelHeight)];
    [_panelView setNeedsDisplay:YES];
}

#pragma mark Two states

- (void)openPanel {
    if (_locked) return;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(closeIfIdle) object:nil];
    [self ensurePanel];
    [self relayoutPanel];
    [_panelView reload];
    [_panel orderFrontRegardless];
    [_panelView resumeExpiryTicker];  // v1.6.2：窗口可见后启动分钟级到期兜底刷新
    _open = YES;
    // v1.7.2：刷新进行中被关掉再打开时，转圈定时器已在 closePanel 里停掉，
    // 这里必须补回来，否则再展开时进度环是静止的，界面看起来像卡死。
    if (_refreshBusy && _panelView.refreshBusy) [self startSpin];
}

- (void)closePanel {
    if (_panel) {
        [_panel orderOut:nil];
        // v1.5.7：不销毁窗口对象（NSApp.windows 会持有它，销毁反而有野指针
        // 风险），而是把 contentSize 压到 1x1，让 WindowServer 归还
        // 840x360 @2x 的 Retina 后备存储。下次展开由 relayoutPanel 恢复。
        [_panel setContentSize:NSMakeSize(1, 1)];
    }
    [_panelView stopEffects];   // v1.6：收起即停表，杜绝后台动画
    // v1.7.2：转圈进度由 AppDelegate 的 0.09s 定时器驱动，不属于 panelView 的
    // effects 体系。旧版收起只停 effects，spinTick 里靠 !_open 早退，定时器本身
    // 仍在每秒 11 次空转，违背「面板收起即零定时器」的口径。
    [self stopSpin];
    [self stopTraeAutoWatch];   // v1.7.8：收起即停自动监视，后台零轮询
    _open = NO;
    _mouseInside = NO;
}

- (void)scheduleClose {
    if (_pinned || _locked || _refreshBusy) return;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(closeIfIdle) object:nil];
    [self performSelector:@selector(closeIfIdle) withObject:nil afterDelay:0.45];
}

- (void)closeIfIdle {
    if (!_pinned && !_mouseInside && _open && !_panelView.showRefreshResult) [self closePanel];
}

- (void)hoverDidEnter {
    // v1.6.5：用户刚点过面板内关闭按钮时，鼠标通常还压在刘海传感器上，
    // 面板收起会让 AppKit 补发一次 mouseEntered；抑制窗口内忽略，避免自己弹回来。
    if (_hoverSuppressUntil) {
        if ([_hoverSuppressUntil timeIntervalSinceNow] > 0) return;
        _hoverSuppressUntil = nil;
    }
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(closeIfIdle) object:nil];
    [self openPanel];
}
- (void)hoverDidExit {
    _hoverSuppressUntil = nil;   // 鼠标已离开刘海区，提前恢复 hover 展开
    [self scheduleClose];
}

#pragma mark QIPanelViewDelegate

- (void)panelDidRequestRefresh:(QIPanelView *)view { [self refreshLatest]; }
/// v1.6.5：面板内关闭按钮。清 pinned 是关键——否则 scheduleClose 会一直 return，
/// 看板只能靠再点一次菜单栏图标取消，而那颗图标可能被其他状态图标遮住。
- (void)panelDidRequestClose:(QIPanelView *)view {
    (void)view;
    _pinned = NO;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(closeIfIdle) object:nil];
    [self closePanel];
    _hoverSuppressUntil = [NSDate dateWithTimeIntervalSinceNow:1.2];
}
- (void)panelDidChangeOrder:(QIPanelView *)view { [self relayoutPanel]; [self updateStatusIcon]; }
- (void)panelMouseDidEnter:(QIPanelView *)view {
    _mouseInside = YES;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(closeIfIdle) object:nil];
}
- (void)panelMouseDidExit:(QIPanelView *)view {
    _mouseInside = NO;
    [self scheduleClose];
}

#pragma mark Refresh scheduler

- (void)startTimer {
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
    NSTimeInterval interval = [QIStore shared].refreshInterval;
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC)),
                              (uint64_t)(interval * NSEC_PER_SEC),
                              30 * NSEC_PER_SEC);   // leeway 30s，允许系统合并唤醒
    __weak QIAppDelegate *weak = self;
    dispatch_source_set_event_handler(_timer, ^{
        QIAppDelegate *s = weak;
        if (!s) return;
        [s refreshNow];   // v1.5：定时刷新同样走服务端直连，不再有「拉起客户端」分支
    });
    dispatch_resume(_timer);
}

- (void)refreshNow {
    __weak QIAppDelegate *weak = self;
    [[QIStore shared] refreshAllWithCompletion:^{
        [weak panelViewReload];
    }];
}

#pragma mark v1.5 获取最新值：强制重导凭据 + 全部来源服务端取数 + 明确反馈

- (void)refreshLatest { [self triggerLatest:YES]; }

/// v1.5.6：用户主动触发的一次性钥匙串授权。静默刷新路径绝不调用它。
/// 不额外弹结果窗：授权后走既有「立即获取最新值」，用看板的刷新四态反馈展示结果，
/// 成功则出现逐包效期，失败则显示「逐包效期不可用」。
- (void)reauthorizeQoderWeb {
    NSError *e = nil;
    [QIQoderWeb authorizeInteractively:&e];
    [self refreshLatest];
}

#pragma mark - v1.7.7 TRAE CN 会话一键恢复

/// 服务端吊销网页会话时，本地 Cookie 往往还没到期，App 自己无法重新认证。
/// 把「找网址 → 登录 → 回来点刷新」压成一步：用 Chrome 打开官网（App 读的是
/// Chrome Default profile，必须指定 Chrome 而不是系统默认浏览器），然后每 3 秒
/// 自动重试取数，成功即停，最多 3 分钟。轮询用完即销毁，不留常驻定时器。
- (void)reloginTraeWeb {
    NSURL *u = [NSURL URLWithString:@"https://www.trae.cn/"];
    NSURL *chrome = [NSWorkspace.sharedWorkspace
                     URLForApplicationWithBundleIdentifier:@"com.google.Chrome"];
    if (chrome) {
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = YES;
        [NSWorkspace.sharedWorkspace openURLs:@[u] withApplicationAtURL:chrome
                                configuration:cfg completionHandler:^(NSRunningApplication *app, NSError *e) {
            if (e) dispatch_async(dispatch_get_main_queue(), ^{
                [NSWorkspace.sharedWorkspace openURL:u];
            });
        }];
    } else {
        [NSWorkspace.sharedWorkspace openURL:u];   // 没装 Chrome 时的兜底
    }

    if (!_open || !_panelView) [self openPanel];
    _panelView.showRefreshResult = YES;
    _panelView.refreshAllLive = NO;
    _panelView.refreshHeadline = @"已打开 Chrome · 等待 TRAE 登录";
    _panelView.refreshDetail = @"登录完成后自动恢复，最多等待 3 分钟";
    [_panelView setNeedsDisplay:YES];

    [_traeWatchTimer invalidate];
    _traeWatchTicks = 0;
    _traeWatchBusy = NO;
    _traeWatchTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                       target:self
                                                     selector:@selector(traeWatchTick)
                                                     userInfo:nil repeats:YES];
    [self traeWatchTick];   // 用户可能已经登录好了，立刻先试一次
}

- (void)stopTraeWatch {
    [_traeWatchTimer invalidate];
    _traeWatchTimer = nil;
    _traeWatchBusy = NO;
}

#pragma mark - v1.7.8 TRAE 失效态自动监视

/// 只在「看板展开 + TRAE 确实处于失效态」时存在。用户主动点卡片触发的 3 秒
/// 快速轮询期间交给那条路径，不重复开表；恢复 / 收起 / 来源被禁用都会停。
- (void)maybeStartTraeAutoWatch {
    if (_traeWatchTimer) return;
    QIProvider *tp = nil;
    for (QIProvider *p in [QIStore shared].activeProviders) {
        if ([p.identifier isEqualToString:@"trae"]) { tp = p; break; }
    }
    if (!_open || !tp || tp.state != QIStateUnavailable) {
        [self stopTraeAutoWatch];
        return;
    }
    if (_traeAutoWatch) return;
    _traeAutoWatch = [NSTimer scheduledTimerWithTimeInterval:15.0
                                                      target:self
                                                    selector:@selector(traeAutoTick)
                                                    userInfo:nil repeats:YES];
    [self traeAutoTick];   // 一展开就先查一次：用户可能刚刚才在浏览器登录
}

- (void)stopTraeAutoWatch {
    [_traeAutoWatch invalidate];
    _traeAutoWatch = nil;
}

- (void)traeAutoTick {
    if (_traeAutoBusy) return;
    _traeAutoBusy = YES;
    __weak QIAppDelegate *weak = self;
    [[QIStore shared] refreshTraeWithCompletion:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            QIAppDelegate *s = weak;
            if (!s) return;
            s->_traeAutoBusy = NO;
            if (!ok) return;
            [s stopTraeAutoWatch];
            [s panelViewReload];
        });
    }];
}

/// 探针：自动监视器是否在跑（不暴露定时器对象本身）。
- (BOOL)traeAutoWatchActiveForProbe { return _traeAutoWatch != nil; }

- (void)traeWatchTick {
    if (_traeWatchBusy || [[QIStore shared] refreshing]) return;
    if (++_traeWatchTicks > 60) {
        [self stopTraeWatch];
        _panelView.refreshHeadline = @"TRAE 登录等待超时";
        _panelView.refreshDetail = @"登录完成即可，展开看板会自动恢复";
        [_panelView setNeedsDisplay:YES];
        return;
    }
    _traeWatchBusy = YES;
    __weak QIAppDelegate *weak = self;
    [[QIStore shared] refreshLatestWithCompletion:^(QIRefreshReport *report) {
        dispatch_async(dispatch_get_main_queue(), ^{
            QIAppDelegate *s = weak;
            if (!s) return;
            s->_traeWatchBusy = NO;
            QIProvider *tp = nil;
            for (QIProvider *p in [QIStore shared].activeProviders) {
                if ([p.identifier isEqualToString:@"trae"]) { tp = p; break; }
            }
            // 来源被用户禁用：没有等待意义，安静停掉。
            if (!tp) { [s stopTraeWatch]; return; }
            if (tp.state == QIStateUnavailable) return;   // 仍未登录，下个 tick 再试
            [s stopTraeWatch];
            s->_panelView.refreshHeadline = @"TRAE 会话已恢复";
            s->_panelView.refreshDetail = report.detail ?: @"积分已重新获取";
            [s->_panelView setNeedsDisplay:YES];
            [NSObject cancelPreviousPerformRequestsWithTarget:s
                                                     selector:@selector(clearRefreshResult) object:nil];
            [s performSelector:@selector(clearRefreshResult) withObject:nil afterDelay:8.0];
        });
    }];
}

/// 看板上失效卡片被点击：TRAE / Qoder CN / Qoder 国际（v1.8.15 补齐）走浏览器恢复路径。
- (void)panel:(QIPanelView *)view didRequestReloginFor:(NSString *)identifier {
    self.lastReloginRouteForProbe = identifier;
    if ([identifier isEqualToString:@"trae"]) [self reloginTraeWeb];
    if ([identifier isEqualToString:@"qoder"]) [self reloginQoderWeb];
    if ([identifier isEqualToString:@"qoder-intl"]) [self reloginQoderIntlWeb];
}

#pragma mark - v1.8.0 Qoder 官网会话一键登录续期

/// 会话到期/失效时本地无法自我重新认证（阿里云 SSO，无静默续期）。
/// 把「找网址 → 登录 → 回来点刷新」压成一步：用 Chrome 打开登录页（App 读的是
/// Chrome Default profile，必须指定 Chrome），然后每 3 秒轻量重试 Qoder 取数，
/// 成功即停，最多 3 分钟。轮询用完即销毁，不留常驻定时器。
- (void)reloginQoderWeb {
    if (getenv("QI_TEST_RELOGIN")) return;   // 探针只验路由，不开 Chrome / 不建轮询
    // v1.8.14：点击续期直接打开 Chrome 登录页。App 读的是 Chrome Default
    // profile，登录页必须在 Chrome 里完成；下面的 3 秒轮询读新 Cookie 自愈。
    NSURL *u = [QIQoderSSO reloginURL];
    NSURL *chrome = [NSWorkspace.sharedWorkspace
                     URLForApplicationWithBundleIdentifier:@"com.google.Chrome"];
    if (chrome) {
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = YES;
        [NSWorkspace.sharedWorkspace openURLs:@[u] withApplicationAtURL:chrome
                                configuration:cfg completionHandler:^(NSRunningApplication *app, NSError *e) {
            if (e) dispatch_async(dispatch_get_main_queue(), ^{
                [NSWorkspace.sharedWorkspace openURL:u];
            });
        }];
    } else {
        [NSWorkspace.sharedWorkspace openURL:u];   // 没装 Chrome 时的兜底
    }

    if (!_open || !_panelView) [self openPanel];
    _panelView.showRefreshResult = YES;
    _panelView.refreshAllLive = NO;
    _panelView.refreshHeadline = @"已打开 Chrome · 等待 Qoder 登录";
    _panelView.refreshDetail = @"登录完成后自动恢复，最多等待 3 分钟";
    [_panelView setNeedsDisplay:YES];

    [_qoderWatchTimer invalidate];
    _qoderWatchTicks = 0;
    _qoderWatchBusy = NO;
    _qoderWatchTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                       target:self
                                                     selector:@selector(qoderWatchTick)
                                                     userInfo:nil repeats:YES];
    [self qoderWatchTick];   // 用户可能已经登录好了，立刻先试一次
}

- (void)stopQoderWatch {
    [_qoderWatchTimer invalidate];
    _qoderWatchTimer = nil;
    _qoderWatchBusy = NO;
}

- (void)qoderWatchTick {
    if (_qoderWatchBusy || [[QIStore shared] refreshing]) return;
    if (++_qoderWatchTicks > 60) {
        [self stopQoderWatch];
        _panelView.refreshHeadline = @"Qoder 登录等待超时";
        _panelView.refreshDetail = @"登录完成即可，下轮刷新会自动恢复";
        [_panelView setNeedsDisplay:YES];
        return;
    }
    _qoderWatchBusy = YES;
    __weak QIAppDelegate *weak = self;
    [[QIStore shared] refreshQoderWithCompletion:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            QIAppDelegate *s = weak;
            if (!s) return;
            s->_qoderWatchBusy = NO;
            QIProvider *qp = nil;
            for (QIProvider *p in [QIStore shared].activeProviders) {
                if ([p.identifier isEqualToString:@"qoder"]) { qp = p; break; }
            }
            if (!qp) { [s stopQoderWatch]; return; }   // 来源被禁用，安静停掉
            if (!ok) return;                            // 仍未登录，下个 tick 再试
            [s stopQoderWatch];
            s->_panelView.refreshHeadline = @"Qoder 会话已恢复";
            s->_panelView.refreshDetail = @"逐包效期已重新获取";
            [s->_panelView setNeedsDisplay:YES];
            [NSObject cancelPreviousPerformRequestsWithTarget:s
                                                     selector:@selector(clearRefreshResult) object:nil];
            [s performSelector:@selector(clearRefreshResult) withObject:nil afterDelay:8.0];
        });
    }];
}

#pragma mark - v1.8.15 Qoder 国际站会话一键登录续期

/// 国际站（qoder-intl）badge「点击登录续期」走 Chrome 打开 qoder.com 登录页，
/// 3 秒轻量轮询只刷新国际版一个来源，成功即停，最多 3 分钟。
- (void)reloginQoderIntlWeb {
    if (getenv("QI_TEST_RELOGIN")) return;   // 探针只验路由，不开 Chrome / 不建轮询
    NSURL *u = [QIQoderIntlWeb reloginURL];
    NSURL *chrome = [NSWorkspace.sharedWorkspace
                     URLForApplicationWithBundleIdentifier:@"com.google.Chrome"];
    if (chrome) {
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = YES;
        [NSWorkspace.sharedWorkspace openURLs:@[u] withApplicationAtURL:chrome
                                configuration:cfg completionHandler:^(NSRunningApplication *app, NSError *e) {
            if (e) dispatch_async(dispatch_get_main_queue(), ^{
                [NSWorkspace.sharedWorkspace openURL:u];
            });
        }];
    } else {
        [NSWorkspace.sharedWorkspace openURL:u];
    }

    if (!_open || !_panelView) [self openPanel];
    _panelView.showRefreshResult = YES;
    _panelView.refreshAllLive = NO;
    _panelView.refreshHeadline = @"已打开 Chrome · 等待 Qoder 国际登录";
    _panelView.refreshDetail = @"登录完成后自动恢复，最多等待 3 分钟";
    [_panelView setNeedsDisplay:YES];

    [_qoderIntlWatchTimer invalidate];
    _qoderIntlWatchTicks = 0;
    _qoderIntlWatchBusy = NO;
    _qoderIntlWatchTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                           target:self
                                                         selector:@selector(qoderIntlWatchTick)
                                                         userInfo:nil repeats:YES];
    [self qoderIntlWatchTick];
}

- (void)stopQoderIntlWatch {
    [_qoderIntlWatchTimer invalidate];
    _qoderIntlWatchTimer = nil;
    _qoderIntlWatchBusy = NO;
}

- (void)qoderIntlWatchTick {
    if (_qoderIntlWatchBusy || [[QIStore shared] refreshing]) return;
    if (++_qoderIntlWatchTicks > 60) {
        [self stopQoderIntlWatch];
        _panelView.refreshHeadline = @"Qoder 国际登录等待超时";
        _panelView.refreshDetail = @"登录完成后下轮刷新自动恢复";
        [_panelView setNeedsDisplay:YES];
        return;
    }
    _qoderIntlWatchBusy = YES;
    __weak QIAppDelegate *weak = self;
    [[QIStore shared] refreshQoderIntlWithCompletion:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            QIAppDelegate *s = weak;
            if (!s) return;
            s->_qoderIntlWatchBusy = NO;
            if (!ok) return;
            [s stopQoderIntlWatch];
            s->_panelView.refreshHeadline = @"Qoder 国际会话已恢复";
            s->_panelView.refreshDetail = @"逐包效期已重新获取";
            [s->_panelView setNeedsDisplay:YES];
            [NSObject cancelPreviousPerformRequestsWithTarget:s
                                                     selector:@selector(clearRefreshResult) object:nil];
            [s performSelector:@selector(clearRefreshResult) withObject:nil afterDelay:8.0];
        });
    }];
}

- (void)triggerLatest:(BOOL)showFeedback {
    if (_refreshBusy) return;
    _refreshBusy = YES;
    if (showFeedback) {
        if (!_open || !_panelView) [self openPanel];
        _panelView.showRefreshResult = NO;
        _panelView.refreshBusy = YES;
        _panelView.refreshPhase = 0;
        [_panelView setNeedsDisplay:YES];
        [self startSpin];
    }
    __weak QIAppDelegate *weak = self;
    [[QIStore shared] refreshLatestWithCompletion:^(QIRefreshReport *report) {
        QIAppDelegate *s = weak;
        if (!s) return;
        s->_refreshBusy = NO;
        if (showFeedback) {
            [s stopSpin];
            s->_panelView.refreshBusy = NO;
            s->_panelView.showRefreshResult = YES;
            s->_panelView.refreshAllLive = report.allLive;
            s->_panelView.refreshHeadline = report.headline ?: @"";
            s->_panelView.refreshDetail = report.detail ?: @"";
        }
        [s panelViewReload];
        // v1.6：只在「用户主动刷新且面板正展开」时播数值解码，静默定时刷新不打扰。
        if (showFeedback && s->_open && s->_panelView)
            [s->_panelView playDecodeAnimation];
        if (showFeedback) {
            [NSObject cancelPreviousPerformRequestsWithTarget:s
                                                     selector:@selector(clearRefreshResult) object:nil];
            [s performSelector:@selector(clearRefreshResult) withObject:nil afterDelay:8.0];
        }
    }];
}

- (void)startSpin {
    [self stopSpin];
    _spinTimer = [NSTimer scheduledTimerWithTimeInterval:0.09
                                                  target:self selector:@selector(spinTick)
                                                userInfo:nil repeats:YES];
}
- (void)spinTick {
    if (!_open || !_panelView) return;
    _panelView.refreshPhase += 0.09;
    if (_panelView.refreshPhase >= 1.0) _panelView.refreshPhase -= 1.0;
    [_panelView setNeedsDisplay:YES];
}
- (void)stopSpin {
    [_spinTimer invalidate];
    _spinTimer = nil;
}
- (void)clearRefreshResult {
    _panelView.showRefreshResult = NO;
    _panelView.refreshHeadline = @"";
    _panelView.refreshDetail = @"";
    [_panelView setNeedsDisplay:YES];
    [self scheduleClose];
}

- (void)panelViewReload {
    // v1.7.2：来源数跨过 2 源 / 3 源的宽度分界时（用户在设置里关掉多个来源），
    // 窗口宽度会变；旧版只在 openPanel 时重排，已展开的面板会停在旧宽度上，
    // 内容被裁掉或被拉出空白。这里发现宽度不一致就立即重排。
    if (_open && _panel) {
        CGFloat want = QIWidthForCount([QIStore shared].activeProviders.count);
        if (fabs(NSWidth(_panel.contentView.bounds) - want) > 0.5) [self relayoutPanel];
    }
    if (_open && _panelView) [_panelView reload];   // v1.5.7：收起时不做无谓重绘
    [self updateStatusIcon];
    [[QIStatusWindow shared] reload];   // 桌面状态窗与看板同步
    // v1.7.8：TRAE 失效且看板展开时挂上轻量监视器。用户登录网页后无需回来
    // 点任何按钮，最多 15 秒后这一列自己恢复；正常态不产生任何定时器。
    [self maybeStartTraeAutoWatch];
}

/// v1.6.6：短重试完成后的重绘入口。跑在主线程，收起时同样只更新状态图标 / 状态窗。
- (void)qoderRetryDidRefresh:(NSNotification *)note {
    (void)note;
    [self panelViewReload];
}

#pragma mark Settings window (real controls, no fake features)

/// v1.5.7：设置窗口关闭后把 contentSize 压到 1x1，归还 520x976 @2x 的
/// Retina 后备存储。窗口对象仍复用、releasedWhenClosed 保持 NO，因此不会
/// 重现 v1.5.3 的野指针崩溃；重新打开时恢复原尺寸。
- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object != _settings) return;
    __weak NSWindow *weakWindow = _settings;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *w = weakWindow;
        if (w && !w.visible) [w setContentSize:NSMakeSize(1, 1)];
    });
}

/// v1.7.3：设置窗口内容整体放进 NSScrollView。
/// 旧版窗口高 976pt，在带 Dock / 菜单栏的小屏上超出可视区域，底部「刷新反馈」
/// 与 node 路径永远看不到且窗口不可滚动。方案：内容保持 520×1054 的固定版式
/// （v1.8.5 第 9 源：1002 → 1028；v1.9.0 第 10 源：1028 → 1054），原样搬到 documentView，窗口高度取固定 660pt（v1.7.4：用户反馈不要铺满
/// 屏幕）与屏幕可用高度的较小者，装不下时出现纵向滚动条；屏幕够高时
/// （autohidesScrollers）不出滚动条。
static CGFloat QISettingsContentHeight(void) {
    // v1.7.4：不再铺满屏幕——用户反馈「直接铺满显示器高度，弄短点」。
    // 内容 976pt 装进 660pt 的窗口，靠 v1.7.3 的滚动容器看剩余部分；
    // 屏幕实在装不下 660（小屏 / 分屏窄列）时再收缩，下限仍 420。
    CGFloat avail = NSScreen.mainScreen.visibleFrame.size.height - 28.0;  // 标题栏
    if (!(avail > 0)) avail = 660.0;      // 离屏探针 / 无屏环境退回固定值
    if (avail < 420.0) avail = 420.0;     // 极小屏至少给一个还能滚动的窗口
    return MIN(660.0, avail);
}

- (void)openSettings {
    CGFloat ch = QISettingsContentHeight();
    if (_settings) {
        [_settings setContentSize:NSMakeSize(520, ch)];  // v1.7.3：按屏幕可用高度恢复
        [_settings center];
        [self refreshCursorStatus];   // 复用窗口时也刷新授权状态行
        [_themePop selectItemAtIndex:(NSInteger)QICurrentBackgroundStyle()];
        [_settings makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        return;
    }
    NSRect f = NSMakeRect(0, 0, 520, ch);
    _settings = [[NSWindow alloc] initWithContentRect:f
                                             styleMask:(NSWindowStyleMaskTitled |
                                                        NSWindowStyleMaskClosable)
                                               backing:NSBackingStoreBuffered defer:NO];
    _settings.title = @"AI 额度看板 · 设置";
    // 修复 2026-11-07 22:10 崩溃：NSWindow 默认 releasedWhenClosed=YES，
    // 关窗时 AppKit 会额外 release，而 ARC 的 strong ivar 仍指向已释放对象；
    // 再次点「设置…」就对野指针发消息（EXC_BAD_ACCESS / objc_msgSend+32）。
    // 置 NO 后窗口常驻复用，既不产生野指针，也不累积窗口对象。
    _settings.releasedWhenClosed = NO;
    _settings.delegate = self;   // v1.5.7：关窗时压缩 contentSize 归还 backing store
    // v1.4：窗口加高 200pt 容纳「兜底策略」，原有控件整体放进上移的容器，
    // 避免逐个改坐标时把既存布局挤出可视区域（原 660 高时末尾两个输入框已越界）。
    // 每新增一个来源，勾选列表就多占 26pt。做法始终一致：窗口同步加高 26pt，
    // body 整体上移 26pt —— 勾选列表向上扩展一行，循环外的所有控件绝对坐标
    // 保持不变，最下方 node 输入框不会被挤进 root 底部的「刷新反馈」区域。
    // v1.6.7 第 5 源：910 → 950 / body 200 → 226；
    // v1.7.0 第 6 源 QuWork：950 → 976 / body 226 → 252。
    // v1.8.4 第 8 源 MonkeyCode：976 → 1002 / body 660 → 686（起点 252 不变）。
    // v1.8.5 第 9 源 Qoder 国际版：1002 → 1028 / body 686 → 712（起点 252 不变）。
    // v1.9.0 第 10 源 TeleAgent：1028 → 1054 / body 712 → 738（起点 252 不变）。
    // v1.7.3：root 不再直接当 contentView，而是作为 NSScrollView 的
    // documentView（固定 520×1054），窗口装不下就整体纵向滚动。
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 520, 1054)];
    NSView *body = [[NSView alloc] initWithFrame:NSMakeRect(0, 252, 520, 738)];
    [root addSubview:body];
    CGFloat L = 24, RW = 472;

    // ---- v1.6.9e 背景样式切换 ----
    // 放在 root 顶部区域里，与窗口顶部保持固定距离；窗口每次加高时同步上移，
    // 不与 body 顶部（252 + 660 = 912）或勾选列表标题冲突。
    // v1.8.5：root 加高 26，背景样式区同步上移 26（971→997 / 967→993 / 946→972）。
    // v1.9.0：第 10 源再上移 26（997→1023 / 993→1019 / 972→998）。
    [root addSubview:[self label:@"看板背景样式" at:NSMakeRect(L, 1023, 130, 20) bold:YES]];
    _themePop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(150, 1019, 190, 26)];
    [_themePop addItemsWithTitles:@[@"经典纯黑", @"深色磨砂", @"毛玻璃", @"EVA 主题"]];
    [_themePop selectItemAtIndex:(NSInteger)QICurrentBackgroundStyle()];
    _themePop.target = self;
    _themePop.action = @selector(changeBackgroundStyle:);
    [root addSubview:_themePop];
    NSTextField *themeHint = [self label:@"切换后立即生效，无需重启 · 纯黑最省资源 · 毛玻璃来自 demo 位图"
                                      at:NSMakeRect(L, 998, RW, 16) bold:NO];
    themeHint.textColor = QIInk3();
    [root addSubview:themeHint];

    // v1.8.1：第 7 源 MiniMax 加入，来源清单整体上移 26pt（620/592 → 646/618）。
    // v1.8.4：第 8 源 MonkeyCode 再上移 26pt（646/618 → 672/644），同时 body
    // 高度 660 → 686、root 976 → 1002、背景样式区整体上移 26，保证底部 node
    // 输入框不与 root 的「获取最新值」分隔线（y=190）重叠。
    // v1.8.5：第 9 源 Qoder 国际版再上移 26pt（672/644 → 698/670），body 686→712、
    // root 1002→1028、背景样式区 971/967/946 → 997/993/972，底部不变。
    // v1.9.0：第 10 源 TeleAgent 再上移 26pt（698/670 → 724/696），body 712→738、
    // root 1028→1054、背景样式区 997/993/972 → 1023/1019/998，底部不变。
    [body addSubview:[self label:@"显示来源（顺序可在看板中拖拽调整）"
                              at:NSMakeRect(L, 724, RW, 20) bold:YES]];
    CGFloat y = 696;
    for (QIProvider *p in [QIStore shared].providers) {
        NSButton *cb = [[NSButton alloc] initWithFrame:NSMakeRect(28, y, 200, 22)];
        cb.buttonType = NSButtonTypeSwitch;
        cb.title = p.name;
        cb.state = [[QIStore shared] isEnabled:p.identifier] ? NSControlStateValueOn : NSControlStateValueOff;
        cb.target = self; cb.action = @selector(toggleSource:);
        cb.identifier = p.identifier;
        [body addSubview:cb];
        y -= 26;
    }
    y -= 12;

    [body addSubview:[self label:@"刷新间隔" at:NSMakeRect(L, y, 90, 22) bold:NO]];
    NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(114, y - 2, 130, 26)];
    [pop addItemsWithTitles:@[@"1 分钟", @"5 分钟", @"15 分钟", @"30 分钟"]];
    NSTimeInterval cur = [QIStore shared].refreshInterval;
    NSArray *vals = @[@60, @300, @900, @1800];
    NSUInteger sel = 1;
    for (NSUInteger i = 0; i < vals.count; i++) if (fabs([vals[i] doubleValue] - cur) < 1) sel = i;
    [pop selectItemAtIndex:sel];
    pop.target = self; pop.action = @selector(changeInterval:);
    [body addSubview:pop];

    NSButton *launch = [[NSButton alloc] initWithFrame:NSMakeRect(268, y, 210, 22)];
    launch.buttonType = NSButtonTypeSwitch;
    launch.title = @"开机自动启动";
    launch.state = [QILaunchAtLogin isEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    launch.target = self; launch.action = @selector(toggleLaunchAtLogin:);
    [body addSubview:launch];
    y -= 40;

    [body addSubview:[self label:@"Cursor 自动读取：首次点一次系统钥匙串授权，之后本机记住，重启无需再点。"
                              at:NSMakeRect(L, y, RW, 18) bold:NO]];
    y -= 20;
    _cursorStatusLabel = [self label:@"" at:NSMakeRect(L, y, RW, 18) bold:NO];
    _cursorStatusLabel.textColor = QIInk3();
    [body addSubview:_cursorStatusLabel];
    [self refreshCursorStatus];
    y -= 28;
    NSButton *auth = [[NSButton alloc] initWithFrame:NSMakeRect(L, y, 160, 28)];
    auth.title = @"授权 Cursor 并刷新";
    auth.bezelStyle = NSBezelStyleRounded;
    auth.target = self; auth.action = @selector(authorizeCursor:);
    [body addSubview:auth];
    NSButton *clearAuth = [[NSButton alloc] initWithFrame:NSMakeRect(L + 170, y, 130, 28)];
    clearAuth.title = @"清除 Cursor 授权";
    clearAuth.bezelStyle = NSBezelStyleRounded;
    clearAuth.target = self; clearAuth.action = @selector(clearCursorAuth:);
    [body addSubview:clearAuth];
    y -= 38;

    _tokenField = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(L, y, 320, 26)];
    _tokenField.placeholderString = @"QI_CURSOR_TOKEN · 粘贴后只存本机钥匙串";
    NSString *existing = [QIKeychain manualTokenForSlot:@"QI_CURSOR_TOKEN"];
    if (existing) _tokenField.stringValue = existing;
    [body addSubview:_tokenField];
    _tokenSaveButton = [[NSButton alloc] initWithFrame:NSMakeRect(352, y, 124, 28)];
    _tokenSaveButton.title = @"保存并刷新";
    _tokenSaveButton.bezelStyle = NSBezelStyleRounded;
    _tokenSaveButton.target = self; _tokenSaveButton.action = @selector(saveToken:);
    [body addSubview:_tokenSaveButton];
    y -= 36;

    _settingsNote = [self label:@"" at:NSMakeRect(L, y, RW, 34) bold:NO];
    _settingsNote.textColor = QIInk3();
    [body addSubview:_settingsNote];
    y -= 14;
    [body addSubview:[self separatorAtY:y width:520]];
    y -= 30;

    // ---- v1.5 本机会话凭据 · 服务端直连（跨设备实时）----
    [body addSubview:[self label:@"本机会话凭据 · 服务端直连（跨设备实时）"
                              at:NSMakeRect(L, y, RW, 20) bold:YES]];
    y -= 26;
    [body addSubview:[self label:@"看板直接向服务端查询计费余额，与本机客户端是否运行、是否登录无关。"
                              at:NSMakeRect(L, y, RW, 17) bold:NO]];
    y -= 20;
    [body addSubview:[self label:@"其他设备上的消耗会计入；查询失败显示「数据不可用」，绝不显示旧值。"
                              at:NSMakeRect(L, y, RW, 17) bold:NO]];
    y -= 28;

    NSButton *reimport = [[NSButton alloc] initWithFrame:NSMakeRect(L, y, 176, 28)];
    reimport.title = @"重新导入凭据并刷新";
    reimport.bezelStyle = NSBezelStyleRounded;
    reimport.target = self; reimport.action = @selector(reimportCredentials:);
    [body addSubview:reimport];
    [body addSubview:[self label:@"只读解密 · 令牌只在内存中 · 不写磁盘"
                              at:NSMakeRect(212, y + 5, 284, 18) bold:NO]];
    y -= 34;

    _credentialStatus = [self label:[[QIStore shared] credentialStatusText]
                                 at:NSMakeRect(L, y, RW, 34) bold:NO];
    _credentialStatus.textColor = QIInk3();
    [body addSubview:_credentialStatus];
    y -= 44;
    [body addSubview:[self separatorAtY:y width:520]];
    y -= 30;

    [body addSubview:[self label:@"Qoder 取数脚本路径（官方 Agent SDK，路径可改）"
                              at:NSMakeRect(L, y, RW, 18) bold:NO]];
    y -= 26;
    NSTextField *path = [[NSTextField alloc] initWithFrame:NSMakeRect(L, y, RW, 24)];
    path.stringValue = [NSUserDefaults.standardUserDefaults stringForKey:@"QI.qoderScript.v1"] ?:
      (QIPrivateConfig(@"qoderScriptPath") ?: @"");
    path.target = self; path.action = @selector(changeQoderPath:);
    path.font = [NSFont systemFontOfSize:10];
    [body addSubview:path];
    y -= 30;
    [body addSubview:[self label:@"node 绝对路径（留空则自动查找；GUI 启动需显式注入 PATH）"
                              at:NSMakeRect(L, y, RW, 18) bold:NO]];
    y -= 24;
    _nodePathField = [[NSTextField alloc] initWithFrame:NSMakeRect(L, y, RW, 24)];
    _nodePathField.stringValue = [NSUserDefaults.standardUserDefaults stringForKey:@"QI.nodePath.v1"] ?: @"";
    _nodePathField.placeholderString = @"留空 = 自动查找本机 node";
    _nodePathField.font = [NSFont systemFontOfSize:10];
    _nodePathField.target = self; _nodePathField.action = @selector(changeNodePath:);
    [body addSubview:_nodePathField];

    // ---- v1.5 获取最新值：无弹窗、无快照、跨设备实时 ----
    [root addSubview:[self separatorAtY:190 width:520]];
    [root addSubview:[self label:@"获取最新值 · 刷新反馈" at:NSMakeRect(L, 160, RW, 20) bold:YES]];
    NSArray *tips = @[
        @"点看板右上刷新钮或右键「立即获取最新值」，全部来源均本次向服务端重新取数。",
        @"不启动任何客户端、不弹登录窗、不读取离线快照；跨设备消耗会计入。",
        @"刷新按钮有按下 / 进行中 / 成功或失败四态，结果在看板标题与页脚停留 8 秒。",
        @"未取到实时值的来源直接显示「数据不可用」，绝不拿旧值冒充当前余额。",
        @"Cursor 授权后本机记住；静默刷新只读本地 0600 文件，绝不静默查系统钥匙串。",
    ];
    CGFloat ty = 134;
    for (NSString *text in tips) {
        NSTextField *tip = [self label:text at:NSMakeRect(L, ty, RW, 18) bold:NO];
        tip.textColor = QIInk3();
        [root addSubview:tip];
        ty -= 22;
    }

    // v1.7.3：内容装进滚动容器。documentView 固定 520×976；窗口高度按屏幕
    // 可用高度收缩，drawsBackground=NO 让窗口底色透出来，观感与旧版一致。
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 520, ch)];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;   // 高度够时不出滚动条，观感同旧版
    scroll.drawsBackground = NO;
    scroll.documentView = root;        // root.autoresizingMask 默认 NotSizable = 固定版式
    _settings.contentView = scroll;
    [_settings center];
    [_settings makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (NSView *)separatorAtY:(CGFloat)y width:(CGFloat)w {
    NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(24, y, w - 48, 1)];
    v.wantsLayer = YES;
    v.layer.backgroundColor = [NSColor separatorColor].CGColor;
    return v;
}

/// v1.5：显式重新导入本机会话凭据。全程无窗口、无 GUI 客户端、无弹窗。
- (void)reimportCredentials:(id)sender {
    _credentialStatus.stringValue = @"正在重新导入本机会话凭据并直连刷新…";
    __weak QIAppDelegate *weak = self;
    [[QIStore shared] reimportCredentialsWithCompletion:^(NSString *status) {
        QIAppDelegate *strong = weak;
        if (!strong) return;
        strong->_credentialStatus.stringValue = status;
        [strong panelViewReload];
    }];
}

- (void)changeNodePath:(NSTextField *)sender {
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSString *v = [sender.stringValue stringByTrimmingCharactersInSet:ws];
    if (v.length) [NSUserDefaults.standardUserDefaults setObject:v forKey:@"QI.nodePath.v1"];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:@"QI.nodePath.v1"];
}

- (NSTextField *)label:(NSString *)text at:(NSRect)r bold:(BOOL)bold {
    NSTextField *l = [[NSTextField alloc] initWithFrame:r];
    l.stringValue = text; l.editable = NO; l.bezeled = NO; l.drawsBackground = NO;
    l.font = [NSFont systemFontOfSize:11 weight:bold ? NSFontWeightSemibold : NSFontWeightRegular];
    l.textColor = [NSColor labelColor];
    return l;
}

- (void)toggleSource:(NSButton *)sender {
    [[QIStore shared] setEnabled:(sender.state == NSControlStateValueOn) forIdentifier:sender.identifier];
    [self relayoutPanel]; [_panelView reload]; [self updateStatusIcon];
}

- (void)changeInterval:(NSPopUpButton *)sender {
    NSArray *vals = @[@60, @300, @900, @1800];
    NSInteger i = sender.indexOfSelectedItem;
    if (i < 0 || i >= (NSInteger)vals.count) return;
    [[QIStore shared] setRefreshInterval:[vals[i] doubleValue]];
    if (!_locked) [self startTimer];
}

/// v1.6.9e：背景样式切换。只写一次 NSUserDefaults + 标记面板重绘，
/// 不重建窗口、不重启 App、不新增定时器；面板收起时只是等下次展开再画。
- (void)changeBackgroundStyle:(NSPopUpButton *)sender {
    NSInteger i = sender.indexOfSelectedItem;
    if (i < 0 || i > 3) return;
    QISetBackgroundStyle((QIBackgroundStyle)i);
    [_panelView setNeedsDisplay:YES];
    NSArray *names = @[@"经典纯黑", @"深色磨砂", @"毛玻璃", @"EVA 主题"];
    _settingsNote.stringValue = [NSString stringWithFormat:
                                 @"背景样式已切换为「%@」，看板立即生效。", names[i]];
}

- (void)toggleLaunchAtLogin:(NSButton *)sender {
    BOOL on = (sender.state == NSControlStateValueOn);
    NSError *err = nil;
    BOOL ok = [QILaunchAtLogin setEnabled:on error:&err];
    if (!ok) {
        sender.state = on ? NSControlStateValueOff : NSControlStateValueOn;
        _settingsNote.stringValue = err.localizedDescription ?: @"设置开机自启失败";
        return;
    }
    _settingsNote.stringValue = [NSString stringWithFormat:@"开机自启：%@",
                                 [QILaunchAtLogin statusDescription]];
}

- (void)refreshCursorStatus {
    if (!_cursorStatusLabel) return;
    _cursorStatusLabel.stringValue = [NSString stringWithFormat:@"当前：%@",
                                      [[QIStore shared] cursorAuthorizationStatusText]];
}

- (void)authorizeCursor:(id)sender {
    _settingsNote.stringValue = @"正在请求系统钥匙串授权…若弹出提示，请点「始终允许」。";
    __weak QIAppDelegate *weak = self;
    [[QIStore shared] authorizeCursorWithCompletion:^(BOOL ok, NSString *message) {
        dispatch_async(dispatch_get_main_queue(), ^{
            QIAppDelegate *strong = weak;
            if (!strong) return;
            strong->_settingsNote.stringValue = message;
            [strong refreshCursorStatus];
            [strong panelViewReload];
        });
    }];
}

- (void)clearCursorAuth:(id)sender {
    [[QIStore shared] clearCursorAuthorization];
    _settingsNote.stringValue = @"已清除 Cursor 授权，看板不再读取本机 Cursor 凭据。";
    [self refreshCursorStatus];
    [self panelViewReload];
}

- (void)saveToken:(id)sender {
    NSError *err = nil;
    BOOL ok = [QIKeychain setManualToken:_tokenField.stringValue
                                 forSlot:@"QI_CURSOR_TOKEN" error:&err];
    if (!ok) {
        _settingsNote.stringValue = err.localizedDescription ?: @"保存失败";
        return;
    }
    _settingsNote.stringValue = @"已写入本机钥匙串，正在刷新全部来源…";
    // v1.7.5：旧版调 refreshNow，其 completion 只重绘看板、从不回来更新这行
    // 提示 —— 刷新结束（无论成败）后「正在刷新…」永久挂在设置窗口，看起来像
    // 卡死。改走带报告的刷新，完成后把结果写回提示行并刷新状态。
    __weak QIAppDelegate *weak = self;
    [[QIStore shared] refreshLatestWithCompletion:^(QIRefreshReport *report) {
        dispatch_async(dispatch_get_main_queue(), ^{
            QIAppDelegate *s = weak;
            if (!s) return;
            s->_settingsNote.stringValue = [NSString stringWithFormat:@"%@ · %@",
                                            report.headline ?: @"刷新完成",
                                            report.detail ?: @""];
            [s refreshCursorStatus];
            [s panelViewReload];
        });
    }];
}

- (void)changeQoderPath:(NSTextField *)sender {
    [NSUserDefaults.standardUserDefaults setObject:sender.stringValue forKey:@"QI.qoderScript.v1"];
}

@end
