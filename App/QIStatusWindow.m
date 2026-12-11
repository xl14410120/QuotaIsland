#import "QIStatusWindow.h"
#import "QICommon.h"
#import "QIStore.h"
#import <AppKit/AppKit.h>

static CGFloat const kWinW = 340.0;
// 每新增一个来源小窗加高 26pt 容纳新行；上部（标题 / 状态 / 分隔线 /
// 来源行）整体上移 26，底部按钮与复选框保持原位。
// v1.6.7 第 5 源 TRAE CN：286 → 312；v1.7.0 第 6 源 QuWork：312 → 338；
// v1.8.1 第 7 源 MiniMax：338 → 364；v1.8.4 第 8 源 MonkeyCode：364 → 390；
// v1.8.5 第 9 源 Qoder 国际版：390 → 416；v1.9.0 第 10 源 TeleAgent：416 → 442
// （上部整体上移 26，底部按钮保持原位）。
static CGFloat const kWinH = 442.0;
static CGFloat const kL = 20.0;
static NSUInteger const kSourceRows = 10;

@interface QIStatusWindow () <NSWindowDelegate> {
    NSWindow *_window;
    NSTextField *_statusLabel;
    NSMutableArray<NSTextField *> *_nameLabels;
    NSMutableArray<NSTextField *> *_valueLabels;
    NSMutableArray<NSView *> *_dots;
}
@end

@implementation QIStatusWindow

+ (instancetype)shared {
    static QIStatusWindow *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [QIStatusWindow new]; });
    return s;
}

- (NSTextField *)label:(NSString *)text frame:(NSRect)r size:(CGFloat)size
                  bold:(BOOL)bold color:(NSColor *)color align:(NSTextAlignment)align {
    NSTextField *l = [[NSTextField alloc] initWithFrame:r];
    l.stringValue = text;
    l.editable = NO; l.bezeled = NO; l.drawsBackground = NO;
    l.font = [NSFont systemFontOfSize:size weight:bold ? NSFontWeightSemibold : NSFontWeightRegular];
    l.textColor = color;
    l.alignment = align;
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    return l;
}

- (NSView *)ruleAtY:(CGFloat)y {
    NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(kL, y, kWinW - 2 * kL, 1)];
    v.wantsLayer = YES;
    v.layer.backgroundColor = QIColor(0xD3, 0xD1, 0xC7, 1).CGColor;
    return v;
}

- (void)buildIfNeeded {
    if (_window) return;
    // 与设置窗口同样的坑：releasedWhenClosed 必须关掉，否则二次打开会野指针崩溃。
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, kWinW, kWinH)
                                          styleMask:(NSWindowStyleMaskTitled |
                                                     NSWindowStyleMaskClosable)
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"AI 额度看板";
    _window.releasedWhenClosed = NO;
    _window.delegate = self;   // v1.5.7：关窗时压缩 contentSize 归还 backing store
    _window.hidesOnDeactivate = NO;
    _window.movableByWindowBackground = NO;
    // 固定浅色外观：系统动态色（labelColor 等）在离屏渲染 / 深色模式下
    // 可能解析成透明，导致标题与来源名消失。这里统一用固定色，所见即所得。
    _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    [_window center];

    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kWinW, kWinH)];
    _window.contentView = root;

    NSColor *ink = QIColor(0x2C, 0x2C, 0x2A, 1);
    [root addSubview:[self label:@"AI 额度看板"
                           frame:NSMakeRect(kL, 404, kWinW - 2 * kL, 24)
                            size:15 bold:YES color:ink align:NSTextAlignmentLeft]];
    _statusLabel = [self label:@"正在同步…"
                         frame:NSMakeRect(kL, 382, kWinW - 2 * kL, 18)
                          size:11 bold:NO color:QIInk3() align:NSTextAlignmentLeft];
    [root addSubview:_statusLabel];
    [root addSubview:[self ruleAtY:372]];

    _nameLabels = [NSMutableArray array];
    _valueLabels = [NSMutableArray array];
    _dots = [NSMutableArray array];
    for (NSUInteger i = 0; i < kSourceRows; i++) {
        CGFloat y = 342 - i * 26;
        NSView *dot = [[NSView alloc] initWithFrame:NSMakeRect(kL, y + 6, 8, 8)];
        dot.wantsLayer = YES;
        dot.layer.cornerRadius = 4;
        dot.layer.backgroundColor = QIInk3().CGColor;
        [root addSubview:dot];
        [_dots addObject:dot];

        NSTextField *name = [self label:@"—"
                                  frame:NSMakeRect(kL + 16, y, 150, 20)
                                   size:12 bold:NO color:ink
                                  align:NSTextAlignmentLeft];
        [root addSubview:name]; [_nameLabels addObject:name];

        NSTextField *val = [self label:@"—"
                                 frame:NSMakeRect(kWinW - kL - 140, y, 140, 20)
                                  size:12 bold:YES color:QIInk2()
                                 align:NSTextAlignmentRight];
        [root addSubview:val]; [_valueLabels addObject:val];
    }
    [root addSubview:[self ruleAtY:80]];

    NSDictionary *btnAttrs = @{NSForegroundColorAttributeName: ink,
                               NSFontAttributeName: [NSFont systemFontOfSize:11]};
    NSArray<NSString *> *titles = @[@"获取最新值", @"显示看板", @"设置…"];
    NSArray<NSString *> *actions = @[@"refresh:", @"showPanel:", @"openSettings:"];
    CGFloat bx[] = {kL, kL + 104, kL + 196};
    CGFloat bw[] = {96.0, 84.0, 84.0};
    for (NSUInteger i = 0; i < 3; i++) {
        NSButton *b = [[NSButton alloc] initWithFrame:NSMakeRect(bx[i], 40, bw[i], 28)];
        b.bezelStyle = NSBezelStyleRounded;
        b.attributedTitle = [[NSAttributedString alloc] initWithString:titles[i]
                                                            attributes:btnAttrs];
        b.target = self; b.action = NSSelectorFromString(actions[i]);
        [root addSubview:b];
    }

    NSButton *showOnLaunch = [[NSButton alloc] initWithFrame:NSMakeRect(kL, 12, kWinW - 2 * kL, 18)];
    showOnLaunch.buttonType = NSButtonTypeSwitch;
    showOnLaunch.attributedTitle = [[NSAttributedString alloc]
        initWithString:@"启动时显示此小窗（默认关闭，点 Dock 图标可唤出）"
            attributes:@{NSForegroundColorAttributeName: QIInk3(),
                         NSFontAttributeName: [NSFont systemFontOfSize:10]}];
    showOnLaunch.state = [NSUserDefaults.standardUserDefaults
                          boolForKey:@"QI.showStatusWindowOnLaunch.v1"]
                         ? NSControlStateValueOn : NSControlStateValueOff;
    showOnLaunch.target = self; showOnLaunch.action = @selector(toggleLaunchVisibility:);
    [root addSubview:showOnLaunch];
}

/// v1.5.7：状态小窗关闭后压到 1x1，归还 340x364 @2x 的 Retina 后备存储；
/// 窗口对象仍复用，不触碰 releasedWhenClosed，避免野指针（v1.9.0：340x442 @2x）。
- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object != _window) return;
    __weak NSWindow *weakWindow = _window;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *w = weakWindow;
        if (w && !w.visible) [w setContentSize:NSMakeSize(1, 1)];
    });
}

- (void)show {
    [self buildIfNeeded];
    [_window setContentSize:NSMakeSize(kWinW, kWinH)];  // v1.5.7：从 1x1 休眠态恢复
    [self reload];
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)reload {
    if (!_window) return;
    QIStore *store = [QIStore shared];
    _statusLabel.stringValue = store.statusLine ?: @"等待首次服务端同步";
    NSArray<QIProvider *> *items = store.activeProviders;
    // v1.6.7：按实际创建的行数遍历，不再写死 4；将来增减来源只需改 kSourceRows。
    for (NSUInteger i = 0; i < _nameLabels.count; i++) {
        NSTextField *name = _nameLabels[i];
        NSTextField *val = _valueLabels[i];
        NSView *dot = _dots[i];
        if (i >= items.count) {
            name.stringValue = @"—"; val.stringValue = @"—";
            dot.layer.backgroundColor = QIInk3().CGColor;
            continue;
        }
        QIProvider *p = items[i];
        name.stringValue = p.name;
        BOOL down = (p.state == QIStateUnavailable || p.state == QIStatePending || !p.value.length);
        val.stringValue = down ? @"数据不可用"
                               : [NSString stringWithFormat:@"%@ %@", p.value, p.unit];
        NSColor *c;
        switch (p.state) {
            case QIStateUnavailable:
            case QIStatePending:   c = QIInk3();   break;
            case QIStateCritical:  c = QIRed();    break;
            case QIStateWarning:
            case QIStateCached:    c = QIOrange(); break;
            default:               c = QIAccentForId(p.identifier);
        }
        dot.layer.backgroundColor = c.CGColor;
        val.textColor = down ? QIInk3() : c;
    }
}

- (void)refresh:(id)sender {
    _statusLabel.stringValue = @"正在直连服务端获取最新值…";
    __weak QIStatusWindow *weak = self;
    [[QIStore shared] refreshLatestWithCompletion:^(QIRefreshReport *report) {
        (void)report;
        dispatch_async(dispatch_get_main_queue(), ^{ [weak reload]; });
    }];
}

- (void)showPanel:(id)sender {
    [self.delegate statusWindowDidRequestPanel:self];
}

- (void)openSettings:(id)sender {
    [self.delegate statusWindowDidRequestSettings:self];
}

- (void)toggleLaunchVisibility:(NSButton *)sender {
    [NSUserDefaults.standardUserDefaults setBool:(sender.state == NSControlStateValueOn)
                                          forKey:@"QI.showStatusWindowOnLaunch.v1"];
}

@end
