#import "QIPanelView.h"
#import "QIStore.h"
#include <stdlib.h>
#include <math.h>

/// 系统「减弱动态效果」开启时不播放任何手感动画。
static BOOL QIReduceMotion(void) {
    if (@available(macOS 10.12, *))
        return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    return NO;
}
static CGFloat QIElapsed(NSDate *start) { return start ? -start.timeIntervalSinceNow : 0; }
static void QIDrawText(NSString *text, NSRect rect, NSFont *font, NSColor *color,
                       NSTextAlignment align);  // 定义见下方，供到期文案的自适应绘制复用

// ---------------------------------------------------------------------------
// v1.6.2 方案 G：到期三档文案 / 倒计时 / 逐笔明细
// ---------------------------------------------------------------------------
static NSTimeZone *QIPanelBillingTZ(void) {
    return [NSTimeZone timeZoneWithName:@"Asia/Shanghai"] ?: NSTimeZone.localTimeZone;
}
static NSCalendar *QIPanelCalendar(void) {
    NSCalendar *c = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    c.timeZone = QIPanelBillingTZ();
    return c;
}
static QIExpiryTier QIExpiryTierFor(NSDate *date) {
    if (!date || date.timeIntervalSinceNow <= 0) return QIExpiryTierNone;
    NSCalendar *c = QIPanelCalendar();
    if ([c isDateInToday:date]) return QIExpiryTierToday;
    if ([c isDateInTomorrow:date]) return QIExpiryTierTomorrow;
    return QIExpiryTierLater;
}
static NSString *QIExpiryLabelFor(QIExpiryTier tier) {
    if (tier == QIExpiryTierToday) return @"今日到期";
    if (tier == QIExpiryTierTomorrow) return @"明日到期";
    return @"下次到期";
}
/// 简短数字：整数不带小数，带小数最多两位。浮层窄，不能照搬两位小数的主数值格式。
static NSString *QIPopNum(double v) {
    NSNumberFormatter *f = [NSNumberFormatter new];
    f.numberStyle = NSNumberFormatterDecimalStyle;
    f.usesGroupingSeparator = YES;
    f.groupingSeparator = @",";
    f.minimumFractionDigits = 0;
    f.maximumFractionDigits = (fabs(v - round(v)) < 0.005) ? 0 : 2;
    return [f stringFromNumber:@(v)] ?: @"0";
}
/// 逐笔倒计时：当天逐秒「剩 6:12:07」，跨天换算「剩 1天10小时」。
static NSString *QICountdownText(NSDate *date) {
    NSTimeInterval left = date ? date.timeIntervalSinceNow : 0;
    if (left <= 0) return @"已到期";
    long s = (long)floor(left);
    long d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60, sec = s % 60;
    if (d > 0) return [NSString stringWithFormat:@"剩 %ld天%ld小时", d, h];
    return [NSString stringWithFormat:@"剩 %ld:%02ld:%02ld", h, m, sec];
}
static NSString *QIDateText(NSString *fmt, NSDate *date) {
    if (!date) return @"—";
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = fmt;
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.timeZone = QIPanelBillingTZ();
    return [f stringFromDate:date] ?: @"—";
}
/// v1.6.3：跨天档位（N天后）浮层逐笔明细带 MM-dd，避免「18:07」被读成今天；
/// 今天 / 明天档位保持短时刻。绘制与探针共用同一口径。
static NSString *QIExpiryEntryLabel(QIExpiryInfo *info, QIExpiryEntry *e) {
    NSString *stamp = QIExpiryTierFor(info.nearest) == QIExpiryTierLater
        ? QIDateText(@"MM-dd HH:mm", e.date) : e.timeText;
    return [NSString stringWithFormat:@"%@ · %@", stamp, e.reason];
}
/// v1.6.3：浮层末行标题。起始日只取「仍有余额」的到期包，故 Qoder 用
/// 「起失效」而非「起到期」，避免与首行最近到期日矛盾。
static NSString *QIExpiryFooterText(QIExpiryInfo *info) {
    NSString *title = info.rolloutTitle ?: @"起滚出";
    return info.rolloutStart
        ? [NSString stringWithFormat:@"%@ %@", QIDateText(@"MM-dd", info.rolloutStart), title]
        : (info.rolloutTitle ? @"近期无失效" : @"近期无滚出");
}
/// 明天 / 更远不误报紧迫：只有当天用橙，剩不到 1 小时转红。
static NSColor *QIExpiryColorFor(QIExpiryInfo *info, QIExpiryTier tier) {
    if (tier == QIExpiryTierToday)
        return info.nearest.timeIntervalSinceNow < 3600 ? QIRed() : QIOrange();
    return QIInk2();
}
static NSString *QIExpiryRowText(QIExpiryInfo *info, QIExpiryTier tier, BOOL open) {
    if (!info.nearest) return @"—";
    NSString *arrow = open ? @"▾" : @"▸";
    if (tier == QIExpiryTierToday || tier == QIExpiryTierTomorrow) {
        return [NSString stringWithFormat:@"%@ %@ · 失效 %@ %@",
                tier == QIExpiryTierToday ? @"今天" : @"明天",
                QIDateText(@"HH:mm", info.nearest), QIPopNum(info.loss), arrow];
    }
    NSDate *todayStart = [QIPanelCalendar() startOfDayForDate:[NSDate date]];
    NSDate *targetStart = [QIPanelCalendar() startOfDayForDate:info.nearest];
    NSInteger days = [QIPanelCalendar() components:NSCalendarUnitDay
                                          fromDate:todayStart toDate:targetStart options:0].day;
    return [NSString stringWithFormat:@"%@ · %ld天后 %@",
            QIDateText(@"MM-dd HH:mm", info.nearest), (long)MAX(1, days), arrow];
}
/// 维度值宽度有限（187pt 列里约 105pt），长文案自动降字号而不截断。
/// v1.6.3：浮层左侧逐笔明细也需要左对齐自适应（跨天时会带 MM-dd 前缀）。
static void QIDrawFittedTextAligned(NSString *text, NSRect rect, CGFloat maxSize,
                                    CGFloat minSize, NSColor *color,
                                    NSTextAlignment align) {
    NSFont *font = [NSFont systemFontOfSize:minSize];
    for (CGFloat s = maxSize; s >= minSize; s -= 0.5) {
        NSFont *f = [NSFont systemFontOfSize:s];
        if ([text sizeWithAttributes:@{NSFontAttributeName: f}].width <= rect.size.width - 2) {
            font = f; break;
        }
    }
    QIDrawText(text, rect, font, color, align);
}
static void QIDrawFittedText(NSString *text, NSRect rect, CGFloat maxSize,
                             CGFloat minSize, NSColor *color) {
    QIDrawFittedTextAligned(text, rect, maxSize, minSize, color, NSTextAlignmentRight);
}
/// demo 的 .row .v 用 var(--mono)，不是系统字体。EVA 维度值走这个函数，
/// 避免系统字体的数字比 demo 更宽更粗，看起来像「大了一号」。
static void QIDrawFittedTextMono(NSString *text, NSRect rect, CGFloat maxSize,
                                 CGFloat minSize, NSColor *color,
                                 NSTextAlignment align) {
    NSFont *font = [NSFont monospacedSystemFontOfSize:minSize weight:NSFontWeightRegular];
    for (CGFloat s = maxSize; s >= minSize; s -= 0.5) {
        NSFont *f = [NSFont monospacedSystemFontOfSize:s weight:NSFontWeightRegular];
        if ([text sizeWithAttributes:@{NSFontAttributeName: f}].width <= rect.size.width - 2) {
            font = f; break;
        }
    }
    QIDrawText(text, rect, font, color, align);
}

/// v1.6 乱码解码：从左到右逐位揭示，未揭示的数字用随机数字占位；
/// 小数点 / 千分位 / 单位等非数字字符始终原样保留，长度与排版恒定。
static NSString *QIDecodedText(NSString *text, CGFloat progress) {
    if (!text.length || progress >= 1) return text ?: @"";
    NSUInteger len = text.length;
    NSUInteger reveal = (NSUInteger)floor(MAX(0, progress) * len);
    NSMutableString *out = [NSMutableString stringWithCapacity:len];
    for (NSUInteger i = 0; i < len; i++) {
        unichar ch = [text characterAtIndex:i];
        if (i < reveal || ch < '0' || ch > '9') [out appendFormat:@"%C", ch];
        else [out appendFormat:@"%C", (unichar)('0' + arc4random_uniform(10))];
    }
    return out;
}

/// v1.6.4：面板四角统一圆角。视图 isFlipped=YES —— NSMinY 是视觉顶边、
/// NSMaxY 是视觉底边。旧版 QIBottomRoundedPath 只圆底部两角，顶部两角是
/// 90° 直角，用户反馈「直角太丑」；现改为四角圆角，与底部 18pt 对称。
/// 顶 / 底半径分开传，便于以后单独微调顶部而不影响底部。
static NSBezierPath *QIPanelRoundedPath(NSRect r, CGFloat topRadius, CGFloat bottomRadius) {
    CGFloat cap = MIN(NSWidth(r), NSHeight(r)) / 2;
    CGFloat tr = MIN(topRadius, cap), br = MIN(bottomRadius, cap);
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(NSMinX(r) + tr, NSMinY(r))];        // 视觉顶边
    [p lineToPoint:NSMakePoint(NSMaxX(r) - tr, NSMinY(r))];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(NSMaxX(r), NSMinY(r))
                                toPoint:NSMakePoint(NSMaxX(r), NSMinY(r) + tr)
                                 radius:tr];                        // 右上
    [p lineToPoint:NSMakePoint(NSMaxX(r), NSMaxY(r) - br)];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(NSMaxX(r), NSMaxY(r))
                                toPoint:NSMakePoint(NSMaxX(r) - br, NSMaxY(r))
                                 radius:br];                        // 右下
    [p lineToPoint:NSMakePoint(NSMinX(r) + br, NSMaxY(r))];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(NSMinX(r), NSMaxY(r))
                                toPoint:NSMakePoint(NSMinX(r), NSMaxY(r) - br)
                                 radius:br];                        // 左下
    [p lineToPoint:NSMakePoint(NSMinX(r), NSMinY(r) + tr)];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(NSMinX(r), NSMinY(r))
                                toPoint:NSMakePoint(NSMinX(r) + tr, NSMinY(r))
                                 radius:tr];                        // 左上
    [p closePath];
    return p;
}

// ---------------------------------------------------------------------------
// v1.6.9d 方案 B：与 quota-island-frosted-glass-real.html 逐像素一致的毛玻璃
//
// demo 的 B 版并不是「一块深色底」，而是：
//   半透明 160deg tint（rgba(40,42,48,.70) → rgba(22,23,28,.77)）
//   + backdrop-filter: blur(24px) saturate(126%) 糊开的彩色壁纸
//   + overlay 混合的 feTurbulence 细颗粒
//   + 180deg 体积渐变
//   + inset 1px 顶高光 / 1px 内描边
// 所以背景是「蓝 / 紫 / 青 / 暖色被糊开的低频色场」，不是中性深灰。
//
// 原生拿不到 demo 那一层壁纸；NSVisualEffectView 在 Borderless +
// NonactivatingPanel 上激活态不稳定，会随真实壁纸明暗变化吃掉白字对比度，
// 而且 cacheDisplayInRect: 抓不到 WindowServer 单独合成的材质。
// v1.6.9 ~ v1.6.9c 用自绘渐变去「近似」，无论怎么调都与 demo 有偏移。
// 现在改为把 demo 的玻璃层离屏烘成 1x / 2x 两张静态位图（去掉文字内容层，
// 圆角、体积渐变、噪点、inset 高光全部烘进去），绘制时按 840×342 points
// 贴回，Retina 下 1680×684 像素正好 1:1，零插值、零偏移。
//
// 同时保留原来的三个工程约束：颜色不随桌面壁纸变化、白字对比度恒定、
// 静态图无请求 / 定时器 / 动态库 / 常驻动画，面板收起开销为 0。
// ---------------------------------------------------------------------------

/// 兼容旧的二态开关：现在等价于「当前样式是否为毛玻璃」。
/// 真正的样式来源统一走 QICommon.h 的 QICurrentBackgroundStyle()。
static BOOL QIFrostedGlassEnabled(void) {
    return QICurrentBackgroundStyle() == QIBackgroundStyleGlass;
}

/// 次级小字随样式走：经典纯黑严格还原 v1.6.8 的 QIInk3()，
/// 深色磨砂 / 毛玻璃底色更亮，用 v1.6.9 起提亮的 QISmallInk()。
/// 一处收敛，绘制层 6 个调用点不用各自判断。
static NSColor *QISmallInk(void) {
    return QICurrentBackgroundStyle() == QIBackgroundStyleClassicBlack
         ? QIInk3() : QISecondaryInk();
}

/// EVA 配色：与 HTML 预览 demo 的 :root 变量逐值一致。
static NSColor *QIEvaLime(void)      { return QIColor(0xC8, 0xFF, 0x2E, 1); }
static NSColor *QIEvaCyan(void)      { return QIColor(0x25, 0xE0, 0xD8, 1); }
static NSColor *QIEvaAmber(void)     { return QIColor(0xFF, 0xB4, 0x27, 1); }
static NSColor *QIEvaRed(void)       { return QIColor(0xFF, 0x3B, 0x34, 1); }
static NSColor *QIEvaInk(void)       { return QIColor(0xE4, 0xED, 0xED, 1); }  // --ink
static NSColor *QIEvaInk2(void)      { return QIColor(0x93, 0xA6, 0xA9, 1); }  // --ink2
static NSColor *QIEvaInk3(void)      { return QIColor(0x5A, 0x6A, 0x6E, 1); }  // --ink3
static NSColor *QIEvaViolet(void)    { return QIColor(0xA9, 0x7B, 0xFF, 1); }  // --violet
/// AppKit 的亚像素抗锯齿让细笔画文字比 Chrome 同色值暗约 20%
/// （实测 #5a6a6e 渲出 #48575b）。EVA 的 10.5px 小字用这个补偿色，
/// 让最终像素对齐 demo，而不是让代码里的 hex 对齐 CSS。
static NSColor *QIEvaTextInk3(void)  { return QIColor(0x6B, 0x7E, 0x83, 1); }

/// demo 的 --c 按槽位固定：U-01 lime / U-02 cyan / U-03 amber / U-04 red /
/// U-05 violet / U-06 cyan / U-07 lime / U-08 amber / U-09 cyan。
/// 这是皮肤识别色；状态语义由底部 badge 独立承载，两者不混用。
static NSColor *QIEvaSlotAccent(NSUInteger i) {
    switch (i % 9) {
        case 0: case 6:         return QIEvaLime();
        case 1: case 5: case 8: return QIEvaCyan();
        case 2: case 7:         return QIEvaAmber();
        case 3:                 return QIEvaRed();
        default:                return QIEvaViolet();
    }
}

// EVA 垂直布局：相对 unit 顶边（y = titleH + 12 = 56），逐项对齐 HTML demo 的
// .unit > .u-head(22) / .u-role / .u-value / .u-cap / .bar / .rows / .u-status。
// 旧值让进度条比 demo 低 8.5pt、行距少 1pt，是「样式不像」的坐标层原因。
static CGFloat const QIEvaRoleY     = 26.0;    // 82
static CGFloat const QIEvaHeroY     = 46.0;    // 102
static CGFloat const QIEvaCapY      = 84.5;    // 140.5
static CGFloat const QIEvaBarY      = 105.5;   // 161.5
static CGFloat const QIEvaRowsY     = 121.5;   // 177.5
static CGFloat const QIEvaRowH      = 23.7;
static CGFloat const QIEvaBadgeGap  = 12.0;    // .u-status margin-top

/// 半透明填充必须走 source over。NSRectFill 使用 copy 合成，会把 alpha
/// 原样写入像素：0.055 的淡虚线变纯白实线、0.32 的条纹变纯黑方块、
/// 0.10 的 track 变实心青条 —— v1.8.13 之前 EVA 皮肤「横线太多 /
/// 进度样式不对」的根因就在这里。
static void QIEvaFill(NSRect r, NSColor *c) {
    [c setFill];
    [[NSBezierPath bezierPathWithRect:r] fill];
}

/// demo 的 .kbd / .badge：1px 实边框 + clip-path 切掉右上 / 左下角。
/// clip 会把斜边上的线一起裁掉，因此只画 4 条直边；用 QIEvaCutPath
/// 整体 stroke 会多出两条 demo 里没有的斜线。
static void QIEvaClipBorder(NSRect r, CGFloat cut, NSColor *c) {
    CGFloat l = NSMinX(r) + 0.5, t = NSMinY(r) + 0.5;
    CGFloat rr = NSMaxX(r) - 0.5, b = NSMaxY(r) - 0.5;
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(l, t)];
    [p lineToPoint:NSMakePoint(rr - cut, t)];
    [p moveToPoint:NSMakePoint(rr, t + cut)];
    [p lineToPoint:NSMakePoint(rr, b)];
    [p lineToPoint:NSMakePoint(l + cut, b)];
    [p moveToPoint:NSMakePoint(l, b - cut)];
    [p lineToPoint:NSMakePoint(l, t)];
    [c setStroke];
    p.lineWidth = 1;
    [p stroke];
}

/// 96pt 静态噪点贴图：整进程只生成一次，供「深色磨砂」样式使用。
/// 一半亮粒、一半暗粒，alpha 上限压得很低，无逐帧计算、无常驻定时器。
static CGColorSpaceRef QIFrostedColorSpace(void) {
    static CGColorSpaceRef cs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cs = CGColorSpaceCreateDeviceRGB(); });
    return cs;
}

static CGImageRef QIFrostedNoiseTile(void) {
    static CGImageRef tile = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        size_t side = 96;
        CGContextRef c = CGBitmapContextCreate(NULL, side, side, 8, 0,
                                               QIFrostedColorSpace(),
                                               kCGImageAlphaPremultipliedLast);
        if (!c) return;
        UInt8 *px = (UInt8 *)CGBitmapContextGetData(c);
        if (px) {
            for (size_t i = 0; i < side * side; i++) {
                UInt8 a = (UInt8)arc4random_uniform(18);
                UInt8 v = (arc4random_uniform(2) == 0) ? a : 0;
                px[i * 4 + 0] = v; px[i * 4 + 1] = v; px[i * 4 + 2] = v;
                px[i * 4 + 3] = a;
            }
        }
        tile = CGBitmapContextCreateImage(c);
        CGContextRelease(c);
    });
    return tile;
}

static NSImage *QIFrostedNoiseImage(void) {
    static NSImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGImageRef cg = QIFrostedNoiseTile();
        if (cg) image = [[NSImage alloc] initWithCGImage:cg size:NSMakeSize(48, 48)];
    });
    return image;
}

/// 样式 0：经典纯黑。v1.6.8 及以前的原样，均匀 #1B1B1D + 18pt 圆角，
/// 不加载任何位图、不生成噪点，是三种样式里开销最低的一种。
static void QIDrawClassicBlack(NSRect b) {
    [QIPanelBG() setFill];
    [QIPanelRoundedPath(b, 18, 18) fill];
}

/// 样式 1：深色磨砂（v1.6.9 首版观感）。
/// 用户当时评价「感觉还是黑色的」，实测背景像素 RGB 在 22~37 之间，
/// 中心略亮、四周压深，无彩色色晕。这里用不透明中性冷灰底 + 一次
/// AppKit 径向提亮 + 静态噪点 + 顶部内高光 / 环形描边还原。
/// 全部 AppKit 绘制，不混 CG 渐变与翻转 CTM（那会产生斜向硬边）。
static void QIDrawDarkFrost(NSRect b) {
    CGFloat w = NSWidth(b), h = NSHeight(b);
    NSBezierPath *shape = QIPanelRoundedPath(b, 18, 18);

    [NSGraphicsContext saveGraphicsState];
    [shape addClip];

    NSGradient *base = [[NSGradient alloc] initWithColors:@[
        QIColor(0x22, 0x24, 0x2B, 1),   // 上 微冷
        QIColor(0x1E, 0x1F, 0x24, 1),
        QIColor(0x1A, 0x1A, 0x1E, 1)    // 下 中性
    ]];
    [base drawInRect:b angle:90];

    // 中心极淡提亮：还原首版「中间略亮、四周压深」的雾面体积感。
    NSGradient *glow = [[NSGradient alloc] initWithColors:@[
        [NSColor colorWithCalibratedWhite:1.0 alpha:0.045],
        [NSColor colorWithCalibratedWhite:1.0 alpha:0.0]
    ]];
    [glow drawFromCenter:NSMakePoint(w * 0.5, h * 0.48) radius:0
                 toCenter:NSMakePoint(w * 0.5, h * 0.48) radius:w * 0.55
                 options:0];

    NSImage *noise = QIFrostedNoiseImage();
    if (noise) {
        [[NSColor colorWithPatternImage:noise] setFill];
        [[NSBezierPath bezierPathWithRect:b] fill];
    }

    [[NSColor colorWithCalibratedWhite:1.0 alpha:0.10] setFill];
    NSRectFill(NSMakeRect(0, 0, w, 1));
    [[NSColor colorWithCalibratedWhite:1.0 alpha:0.055] setStroke];
    [shape setLineWidth:1.0];
    [shape stroke];

    [NSGraphicsContext restoreGraphicsState];
}

/// 玻璃背景位图：整进程只加载一次。两张 NSBitmapImageRep 共用一个
/// 840×342 points 的 NSImage，AppKit 按当前上下文自动选 1x / 2x。
static NSImage *QIFrostedBackdropImage(void) {
    static NSImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *bundle = NSBundle.mainBundle;
        NSImage *img = [[NSImage alloc]
                        initWithSize:NSMakeSize(QIMaxWidth, QIPanelHeight)];
        for (NSString *name in @[@"frosted-bg", @"frosted-bg@2x"]) {
            NSString *path = [bundle pathForResource:name ofType:@"png"];
            if (!path) continue;
            NSBitmapImageRep *rep = (NSBitmapImageRep *)
                [NSBitmapImageRep imageRepWithContentsOfFile:path];
            if (!rep) continue;
            [rep setSize:NSMakeSize(QIMaxWidth, QIPanelHeight)];
            [img addRepresentation:rep];
        }
        if (img.representations.count) image = img;
    });
    return image;
}

/// AppKit 把 sRGB 位图渲染进离屏 / 窗口缓冲时整体会压暗一档：同一个
/// QIPanelBG #1B1B1D 在 screenshot 里只输出 #151516。这层极淡中性白是
/// 对管线的校准，让原生观感与 demo 的亮度对齐；色相、噪点、体积渐变
/// 全部来自位图本身，不额外改变。QI_GLASS_LIFT 可覆盖，便于实测调参。
static CGFloat QIGlassLift(void) {
    NSString *s = NSProcessInfo.processInfo.environment[@"QI_GLASS_LIFT"];
    return s ? (CGFloat)s.doubleValue : 0.06;  // 实测扫描 0.00~0.22，0.06 最接近 demo
}

/// 方案 B 本体：把 demo 的玻璃层按 points 尺寸贴回，圆角裁剪兜底。
static void QIDrawFrostedGlass(NSRect b) {
    NSBezierPath *shape = QIPanelRoundedPath(b, 18, 18);
    NSImage *bg = QIFrostedBackdropImage();

    [NSGraphicsContext saveGraphicsState];
    [shape addClip];
    if (bg) {
        [bg drawInRect:b
              fromRect:NSZeroRect
             operation:NSCompositingOperationSourceOver
              fraction:1.0];
        CGFloat lift = QIGlassLift();
        if (lift > 0) {
            [[NSColor colorWithCalibratedWhite:1.0 alpha:lift] setFill];
            NSRectFillUsingOperation(b, NSCompositingOperationSourceOver);
        }
    } else {
        // 资源缺失兜底：退回旧的纯黑底，不让面板变透明。
        [QIPanelBG() setFill];
        [shape fill];
    }
    [NSGraphicsContext restoreGraphicsState];
}

static NSBezierPath *QIEvaCutPath(NSRect r, CGFloat cut);  // 定义见下方，供面板外框共用

/// 样式 3：EVA / NERV 终端风。与 HTML 预览 demo 同一套视觉语言：
/// 近黑底 + 青色细网格 + CRT 扫描线 + 荧光绿角标 / 顶部高光线 + 中心绿晕。
/// 外框按 demo 的 clip-path 切右上角 / 左下角 18pt，而非圆角。
/// 静态绘制，无位图依赖、无定时器。视图 isFlipped=YES，NSMinY 是视觉顶边。
static void QIDrawEVA(NSRect b) {
    CGFloat w = NSWidth(b), h = NSHeight(b);
    NSBezierPath *shape = QIEvaCutPath(b, 18);

    [NSGraphicsContext saveGraphicsState];
    [shape addClip];

    // demo 的 .terminal 背景是纯 --panel #080d11；body 上的径向绿晕被
    // 不透明面板完全盖住，所以这里既不做中心绿晕也不做明暗渐变，
    // 否则整块看板会偏绿，与 demo 的蓝黑底不一致。
    [QIColor(0x08, 0x0D, 0x11, 1) setFill];
    [shape fill];

    // demo 的 .terminal 背景是纯 --panel #080d11，body 上的网格被不透明面板
    // 完全遮住。这里不画方格网格，只保留 .terminal::after 的 CRT 扫描线，
    // 否则整块看板会浮出一层 demo 里没有的青绿方格。
    // CRT 扫描线：每 4pt 一条暗线，对应 demo 的 repeating-linear-gradient。
    NSBezierPath *scan = [NSBezierPath bezierPath];
    for (CGFloat y = 3; y < h; y += 4) {
        [scan moveToPoint:NSMakePoint(NSMinX(b), y)];
        [scan lineToPoint:NSMakePoint(NSMaxX(b), y)];
    }
    [[NSColor colorWithCalibratedWhite:0 alpha:0.12] setStroke];
    scan.lineWidth = 1;
    [scan stroke];

    // 荧光绿角标：左上 / 右下 L 形，对应 demo 的 .c-tl / .c-br
    [[QIEvaLime() colorWithAlphaComponent:0.75] setStroke];
    NSBezierPath *corner = [NSBezierPath bezierPath];
    corner.lineWidth = 2;
    [corner moveToPoint:NSMakePoint(6, 18)]; [corner lineToPoint:NSMakePoint(6, 6)];
    [corner lineToPoint:NSMakePoint(18, 6)];
    [corner moveToPoint:NSMakePoint(w - 18, h - 6)]; [corner lineToPoint:NSMakePoint(w - 6, h - 6)];
    [corner lineToPoint:NSMakePoint(w - 6, h - 18)];
    [corner stroke];

    // 顶部高光线：标题栏底边，荧光绿向右渐隐（demo 的 .topbar::after）
    NSGradient *hi = [[NSGradient alloc] initWithColors:@[
        [QIEvaLime() colorWithAlphaComponent:0.85],
        [QIEvaLime() colorWithAlphaComponent:0.0]
    ]];
    [hi drawInRect:NSMakeRect(0, QITitleHeight - 2, w * 0.64, 2) angle:0];

    // demo 的 .terminal：1px solid var(--line) + clip-path 切右上 / 左下
    // 18px。clip 会把斜边上的线裁掉，所以只描 4 条直边。
    QIEvaClipBorder(b, 18, [QIEvaLime() colorWithAlphaComponent:0.16]);

    [NSGraphicsContext restoreGraphicsState];
}

/// 语义优先于装饰：告急 / 缓存 / 不可用时覆盖来源识别色。
static NSColor *QIEffectiveAccent(QIProvider *p) {
    switch (p.state) {
        case QIStateUnavailable:
        case QIStatePending:      return QIInk3();
        case QIStateCached:       return QIOrange();
        case QIStateCritical:     return QIRed();
        case QIStateWarning:      return QIOrange();
        default:                  return QIAccentForId(p.identifier);
    }
}

static void QIDrawText(NSString *text, NSRect rect, NSFont *font, NSColor *color,
                       NSTextAlignment align) {
    if (!text.length) return;
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.alignment = align;
    ps.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *attrs = @{NSFontAttributeName: font,
                            NSForegroundColorAttributeName: color,
                            NSParagraphStyleAttributeName: ps};
    [text drawInRect:rect withAttributes:attrs];
}

/// 徽章 / 圆形按钮内的文字按字形 capHeight 精确垂直居中。
/// drawInRect: 会把 line fragment 顶边对齐 rect.origin.y，直接传整个 badge
/// 会让文字明显偏上（v1.1 用户截图反馈），这里按字体度量反推 fragment 顶边。
static void QIDrawTextVCentered(NSString *text, NSRect box, NSFont *font,
                                NSColor *color, NSTextAlignment align) {
    if (!text.length) return;
    CGFloat lineH = font.ascender - font.descender;
    CGFloat y = NSMidY(box) - font.ascender + font.capHeight / 2.0;
    QIDrawText(text, NSMakeRect(box.origin.x, y, box.size.width, lineH + 2),
               font, color, align);
}

// ---------------------------------------------------------------------------
// v1.8.13 EVA 皮肤：只在 EVA 背景样式下叠加的内容层视觉。
// 数据口径、文案、坐标尺寸、命中测试一律沿用既有逻辑，这里只加装饰绘制，
// 所以其他三种样式逐像素不变。视图 isFlipped=YES，NSMinY 是视觉顶边。
// ---------------------------------------------------------------------------

/// NERV 六边形徽标。filled=YES 实心荧光绿 + 深色字，用在标题栏左侧。
static void QIEvaHex(NSRect r, BOOL filled) {
    NSBezierPath *p = [NSBezierPath bezierPath];
    CGFloat cx = NSMidX(r), cy = NSMidY(r);
    CGFloat rx = NSWidth(r) * 0.5, ry = NSHeight(r) * 0.5;
    for (int i = 0; i < 6; i++) {
        CGFloat a = M_PI / 180.0 * (60 * i - 90);
        NSPoint pt = NSMakePoint(cx + rx * cos(a), cy + ry * sin(a));
        if (i == 0) [p moveToPoint:pt]; else [p lineToPoint:pt];
    }
    [p closePath];
    if (filled) {
        [QIEvaLime() setFill]; [p fill];
    } else {
        [[QIEvaLime() colorWithAlphaComponent:0.12] setFill]; [p fill];
        [[QIEvaLime() colorWithAlphaComponent:0.85] setStroke]; p.lineWidth = 1; [p stroke];
    }
}

/// 切角矩形路径：右上 / 左下切角，对应 demo 的 badge / panel clip-path。
static NSBezierPath *QIEvaCutPath(NSRect r, CGFloat cut) {
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(NSMinX(r), NSMinY(r))];
    [p lineToPoint:NSMakePoint(NSMaxX(r) - cut, NSMinY(r))];
    [p lineToPoint:NSMakePoint(NSMaxX(r), NSMinY(r) + cut)];
    [p lineToPoint:NSMakePoint(NSMaxX(r), NSMaxY(r))];
    [p lineToPoint:NSMakePoint(NSMinX(r) + cut, NSMaxY(r))];
    [p lineToPoint:NSMakePoint(NSMinX(r), NSMaxY(r) - cut)];
    [p closePath];
    return p;
}

/// 带荧光阴影的数值文字。shadowBlur 只作用于这一处绘制，绘制后立即恢复。
static void QIEvaGlowText(NSString *text, NSRect rect, NSFont *font,
                          NSColor *color, NSColor *glow, NSTextAlignment align) {
    if (!text.length) return;
    NSShadow *sh = [NSShadow new];
    sh.shadowColor = glow ?: [color colorWithAlphaComponent:0.55];
    sh.shadowBlurRadius = 14;                 // demo: text-shadow 0 0 14px
    sh.shadowOffset = NSZeroSize;
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.alignment = align;
    ps.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *attrs = @{NSFontAttributeName: font,
                            NSForegroundColorAttributeName: color,
                            NSParagraphStyleAttributeName: ps,
                            NSKernAttributeName: @(-1.0)};   // demo: letter-spacing -1px
    [NSGraphicsContext saveGraphicsState];
    [sh set];
    [text drawInRect:rect withAttributes:attrs];
    [NSGraphicsContext restoreGraphicsState];
}

/// EVA 维度值配色，严格按 demo 的 .v / .hot / .warn / .dim：
/// 默认 --ink，含「到期 / 失效 / 天数」用琥珀，失败/缺失用红，中性说明用 --ink2。
static NSColor *QIEvaDimValueColor(NSString *label, NSString *value, NSColor *accent) {
    if ([value containsString:@"无到期积分"] || [value containsString:@"日期不可知"] ||
        [value containsString:@"不适用"]) return QIEvaInk2();
    if ([value containsString:@"待续期"] || [value containsString:@"缺失"] ||
        [value containsString:@"失效"] || [label containsString:@"会话"])
        return QIEvaRed();
    if ([label containsString:@"到期"] || [label containsString:@"已用"] ||
        [value containsString:@"天后"] || [value containsString:@"积分"])
        return QIEvaAmber();
    return QIEvaInk();
}

/// 维度值按语义着色，避免整块看板只剩蓝白两色。
/// v1.7.0：QuWork 没有积分包明细与具体到期日，「无到期积分 / 日期不可知」
/// 是文档明确的中性事实，不是「有东西快到期」的告警；若沿用标签里有
/// 「到期」就染橙的旧规则，整列会出现无谓的橙色，与用户的观感要求冲突。
static NSColor *QIDimValueColor(NSString *label, NSString *value, NSColor *accent) {
    if ([value containsString:@"无到期积分"] || [value containsString:@"日期不可知"])
        return QISmallInk();
    if ([label containsString:@"到期"] || [label containsString:@"重置周期"] ||
        [label containsString:@"周期重置"]) return QIOrange();
    if ([label containsString:@"已用"]) return QIRose();
    if ([label containsString:@"剩余"]) return accent;
    return QIInk2();
}

@interface QIPanelView () {
    NSTrackingArea *_tracking;
    NSInteger _dragFrom;
    NSInteger _dragInsert;
    NSPoint _dragStart;
    BOOL _dragging;
    BOOL _refreshPressed;
    BOOL _closeHover;            // v1.6.5：关闭按钮 hover / 按下态
    BOOL _closePressed;

    NSTimer *_fxTimer;              // v1.6：三效果共用，只在有活动动画时存在
    BOOL    _decodeActive;
    NSDate *_decodeStart;
    CGFloat _decodeProgress;
    BOOL    _rippleActive;
    NSDate *_rippleStart;
    CGFloat _rippleProgress;
    NSPoint _rippleAt;
    BOOL    _magnetActive;
    NSPoint _magnetOffset;          // 视觉偏移，命中区始终用未偏移的按钮矩形
    BOOL    _magnetReturning;
    NSDate *_magnetReturnStart;
    NSPoint _magnetReturnFrom;

    NSInteger _hoverExpiryCol;      // v1.6.2：-1 = 无悬浮；>=0 = 展开该列的逐笔到期
    CGFloat  _popAlpha;             // 浮层滑入淡入进度 0...1
    NSDate  *_popStart;
    BOOL     _popAnimating;
    NSTimer *_expiryTicker;         // 浮层打开 1s / 面板展开 60s / 收起停表

    CGFloat  _scrollX;              // v1.6.7：当前横向偏移（已绘制值）
    CGFloat  _scrollTarget;         // 缓动目标，静止时与 _scrollX 相等
    NSDate  *_scrollLastEvent;      // 最后一次滚轮事件，用于判定「松手」并吸附到整栏
    BOOL     _scrollOverride;       // 探针/离屏截图强制设定偏移，跳过缓动
}
- (void)startExpiryTicker:(NSTimeInterval)interval;
- (void)stopExpiryTicker;
- (NSRect)expiryRowRectForColumn:(NSUInteger)i;
- (NSRect)expiryPopoverRectForColumn:(NSUInteger)i provider:(QIProvider *)p;
- (NSRect)expiryDirtyRect;
- (void)ensureFXTimer;
- (void)drawExpiryPopoverForColumn:(NSUInteger)i provider:(QIProvider *)p;
- (NSInteger)columnAtPoint:(NSPoint)pt;
- (CGFloat)pageStep;
- (NSUInteger)nearestPageForOffset:(CGFloat)x;
@end

@implementation QIPanelView

- (instancetype)initWithFrame:(NSRect)frameRect {
    if ((self = [super initWithFrame:frameRect])) {
        _dragFrom = -1; _dragInsert = -1;
        _hoverExpiryCol = -1;
        _statusLine = @"等待首次服务端同步";
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

+ (BOOL)frostedGlassEnabled { return QIFrostedGlassEnabled(); }
+ (QIBackgroundStyle)currentBackgroundStyle { return QICurrentBackgroundStyle(); }
+ (BOOL)frostedBackdropIsCached {
    NSImage *a = QIFrostedBackdropImage();
    NSImage *b = QIFrostedBackdropImage();
    return a != nil && a == b && a.representations.count == 2;
}

#pragma mark v1.6.9 文案去重：绘制层文案的唯一来源

/// 标题栏副文案。v1.6.9 之前常态会画「更新 <statusLine>」，与页脚左的
/// <statusLine> 逐字重复；现在常态留白，只在刷新三态给出简短反馈。
/// v1.7.6：标题栏「只读」徽章已移除（App 本就只做服务端只读，常驻陈述
/// 无操作含义）；只读边界由设置窗口与文档说明。
- (NSString *)titleStatusText {
    if (NSWidth(self.bounds) < 560) return nil;   // compact 模式本就不画副文案
    if (_refreshBusy) return @"正在获取最新值…";
    if (_showRefreshResult && self.refreshHeadline.length) return self.refreshHeadline;
    return nil;
}

/// 页脚左：唯一的同步元信息位置（时间 · 实时项数 · 刷新间隔）。
- (NSString *)footerLeftText {
    if (_refreshBusy) return @"正在直连服务端获取最新值 · 不启动客户端、不使用快照";
    if (_showRefreshResult && self.refreshDetail.length) return self.refreshDetail;
    return self.statusLine ?: @"";
}

/// v1.8.9：9 个来源里最近一笔「仍有余额」的临期。
/// 关键：取 expiry.rolloutStart（构造时只收 remain>0 的包），不取 nearest——
/// nearest 会把 remain=0 的空包算进来（如 WorkBuddy AI 11-30 已归零），
/// 那不是真正会损失积分的日子。rolloutStart 才是「有积分可损失的最早一天」。
- (NSString *)nearestEffectiveExpiryText {
    QIProvider *hit = nil;
    NSDate *best = nil;
    for (QIProvider *p in self.providers) {
        NSDate *d = p.expiry.rolloutStart;
        if (!d || d.timeIntervalSinceNow <= 0) continue;
        if (!best || [d compare:best] == NSOrderedAscending) {
            best = d;
            hit = p;
        }
    }
    if (!hit || !best) return nil;
    NSCalendar *cal = QIPanelCalendar();
    NSDate *todayStart = [cal startOfDayForDate:[NSDate date]];
    NSDate *targetStart = [cal startOfDayForDate:best];
    NSInteger days = [cal components:NSCalendarUnitDay fromDate:todayStart
                              toDate:targetStart options:0].day;
    NSString *when = days <= 0 ? @"今天"
                   : (days == 1 ? @"明天"
                                : [NSString stringWithFormat:@"%ld天后", (long)MAX(1, days)]);
    return [NSString stringWithFormat:@"最近临期 · %@ %@ · %@",
            hit.name, QIDateText(@"MM-dd", best), when];
}

/// 页脚右：常态显示「最近有效临期」；刷新结果态仍显示结果提示。
- (NSString *)footerRightText {
    if (NSWidth(self.bounds) < 560) return nil;
    if (_showRefreshResult) return @"本次刷新结果";
    return [self nearestEffectiveExpiryText];
}

- (void)reload {
    self.providers = [QIStore shared].activeProviders;
    self.statusLine = [QIStore shared].statusLine;
    // v1.6.7：来源数可能变化（用户在设置里开关），把偏移夹回新的可滚范围，
    // 否则会停在一片空白里。
    CGFloat max = [self maxScrollOffset];
    if (_scrollX > max) _scrollX = _scrollTarget = max;
    if ((NSInteger)self.providers.count <= _hoverExpiryCol) [self setExpiryHoverColumn:-1];
    [self setNeedsDisplay:YES];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_tracking) [self removeTrackingArea:_tracking];
    _tracking = [[NSTrackingArea alloc] initWithRect:self.bounds
                                             options:(NSTrackingMouseEnteredAndExited |
                                                      NSTrackingMouseMoved |
                                                      NSTrackingActiveAlways |
                                                      NSTrackingInVisibleRect)
                                               owner:self userInfo:nil];
    [self addTrackingArea:_tracking];
}

- (void)mouseEntered:(NSEvent *)event {
    if ([self.delegate respondsToSelector:@selector(panelMouseDidEnter:)])
        [self.delegate panelMouseDidEnter:self];
}
- (void)mouseExited:(NSEvent *)event {
    if (_magnetActive) { _magnetActive = NO; [self beginMagnetReturn]; }
    _closeHover = NO; _closePressed = NO;   // v1.6.5：离开面板清掉按钮态
    [self setExpiryHoverColumn:-1];   // v1.6.2：离开面板即收起浮层，1s 计时退回 60s
    if ([self.delegate respondsToSelector:@selector(panelMouseDidExit:)])
        [self.delegate panelMouseDidExit:self];
}

#pragma mark v1.6.7 Horizontal paging

/// EVA 皮肤是否激活。绘制、命中区、浮层坐标共用这一个判断，避免
/// 视觉按 demo 重排后鼠标还落在旧位置。探针 override 也要认。
- (BOOL)evaSkinActive {
    if (self.backgroundStyleOverride)
        return self.backgroundStyleOverride.integerValue == 3;
    if (self.frostedGlassOverride) return NO;
    return QICurrentBackgroundStyle() == QIBackgroundStyleEVA;
}

- (CGFloat)columnWidth { return QIColForViewport(self.providers.count); }
- (CGFloat)columnX:(NSUInteger)i {
    // 所有命中测试 / 到期浮层 / 拖拽插入线都基于 columnX，因此只需在这里
    // 减掉偏移，整块看板（含横滑露出的第 5/6 栏）就自动跟随平移，无需逐个改坐标。
    return QIPad + i * ([self columnWidth] + QIGap) - _scrollX;
}
- (CGFloat)scrollOffset { return _scrollX; }
- (NSUInteger)visibleColumnCount { return QIVisibleColumns; }
- (CGFloat)maxScrollOffset {
    return QIScrollRangeForCount(self.providers.count, self.bounds.size.width);
}

#pragma mark v1.7.0 动态分页几何

/// 翻一页 = 平移一栏（列宽 + 栏间距）。6 源内容宽 1246、视口 840，
/// 可滑 406 = 2 × 203，正好 3 页；5 源可滑 203 = 1 × 203，正好 2 页。
- (CGFloat)pageStep { return [self columnWidth] + QIGap; }

/// 页数 = 1 + 可滑距离能塞下多少个整栏步进。最后一页不足一栏时也另算一页，
/// 保证末端列一定完整露出。-0.001 是给 406/203 这类浮点商留的容差。
- (NSUInteger)pageCount {
    CGFloat max = [self maxScrollOffset];
    CGFloat step = [self pageStep];
    if (max <= 0 || step <= 0) return 1;
    return 1 + (NSUInteger)ceil(max / step - 0.001);
}

/// 第 0 页贴左；最后一页一律贴到 maxScrollOffset，避免末尾留半张卡片；
/// 中间页按整栏步进。所有翻页 / 吸附 / 圆点都只认这里算出的偏移。
- (CGFloat)offsetForPage:(NSUInteger)page {
    CGFloat max = [self maxScrollOffset];
    if (max <= 0 || page == 0) return 0;
    NSUInteger cnt = [self pageCount];
    if (page >= cnt - 1) return max;
    return MIN(max, page * [self pageStep]);
}

/// 找离给定偏移最近的页；不用 round(x/step)，因为最后一页的偏移
/// 可能不足一整栏，四舍五入会把它误判成倒数第二页。
- (NSUInteger)nearestPageForOffset:(CGFloat)x {
    NSUInteger cnt = [self pageCount], best = 0;
    CGFloat bestD = CGFLOAT_MAX;
    for (NSUInteger i = 0; i < cnt; i++) {
        CGFloat d = fabs(x - [self offsetForPage:i]);
        if (d < bestD) { bestD = d; best = i; }
    }
    return best;
}
- (NSUInteger)currentPage { return [self nearestPageForOffset:_scrollX]; }

- (CGFloat)scrollOffsetOverride {
    return _scrollOverride ? _scrollX : -1;
}
/// v1.7.5 探针：滚轮写入的目标偏移（缓动的最终值）。scrollOffset 是缓动中的
/// 实时值，合成事件后立刻读会得到旧位置，断言必须看 target。
- (CGFloat)scrollTargetForProbe {
    return _scrollTarget;
}
- (void)setScrollOffsetOverride:(CGFloat)x {
    if (x < 0) {                     // 负数 = 取消强制定位，交回自动缓动
        _scrollOverride = NO;
        [self setNeedsDisplay:YES];
        return;
    }
    _scrollOverride = YES;
    CGFloat max = [self maxScrollOffset];
    _scrollX = _scrollTarget = MAX(0, MIN(max, x));
    _scrollLastEvent = nil;
    [self setNeedsDisplay:YES];
}

/// 列内容可视区（不含标题栏 / 页脚）。横滑时超出此区的内容一律裁掉，
/// 避免滚出视口的栏画到按钮、状态栏或面板外面。
- (NSRect)columnClipRect {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    CGFloat titleH = (w < 560) ? 62 : QITitleHeight;
    return NSMakeRect(QIPad - QIGap / 2, titleH,
                      w - 2 * QIPad + QIGap, h - titleH - QIFooterHeight);
}

/// 标题栏右侧的分页控件矩形（N 个圆点 + 左右小箭头），仅在可横滑时出现。
/// v1.7.0：圆点数量随页数变化（5 源 2 个 / 6 源 3 个），矩形本身保持不动，
/// 3 个圆点仍落在两个箭头之间的 44pt 内。放在关闭按钮左侧，不与按钮重叠。
- (NSRect)pageControlRect {
    CGFloat w = self.bounds.size.width;
    // EVA：demo 的 6 枚圆点排在 ‹ 左侧，间距 9pt、直径 5pt，占 51pt。
    if ([self evaSkinActive]) return NSMakeRect(w - 162, 18, 51, 20);
    return NSMakeRect(w - QIPad - 60 - 96, 18, 84, 20);
}
- (NSRect)pageLeftRect {
    if ([self evaSkinActive])
        return NSMakeRect(self.bounds.size.width - 102, 18, 20, 20);
    NSRect r = [self pageControlRect];
    return NSMakeRect(NSMinX(r), NSMinY(r), 20, NSHeight(r));
}
- (NSRect)pageRightRect {
    if ([self evaSkinActive])
        return NSMakeRect(self.bounds.size.width - 72, 18, 20, 20);
    NSRect r = [self pageControlRect];
    return NSMakeRect(NSMaxX(r) - 20, NSMinY(r), 20, NSHeight(r));
}

/// 触控板横滑 / 鼠标滚轮驱动。只更新目标值并按需启动共用的 _fxTimer 缓动，
/// 不新建任何定时器；静止超过 0.18s 自动吸附到最近的一页（页数动态计算）。
- (void)scrollByDelta:(CGFloat)delta {
    CGFloat max = [self maxScrollOffset];
    if (max <= 0 || _scrollOverride) return;
    _scrollTarget = MAX(0, MIN(max, _scrollTarget + delta));
    _scrollLastEvent = [NSDate date];
    [self setExpiryHoverColumn:-1];       // 滚动时收起浮层，避免它跟着乱飘
    [self ensureFXTimer];
}
- (void)scrollToPage:(NSUInteger)page animated:(BOOL)animated {
    // v1.7.0：目标偏移交给统一的分页几何，越界页码夹到最后一页。
    CGFloat target = [self offsetForPage:MIN(page, [self pageCount] - 1)];
    _scrollOverride = NO;
    _scrollLastEvent = nil;
    if (!animated || QIReduceMotion()) {
        _scrollX = _scrollTarget = target;
        [self setNeedsDisplay:YES];
    } else {
        _scrollTarget = target;
        [self ensureFXTimer];
    }
    [self setExpiryHoverColumn:-1];
}
- (void)resetScroll {
    _scrollX = _scrollTarget = 0;
    _scrollLastEvent = nil;
    _scrollOverride = NO;
}

- (void)scrollWheel:(NSEvent *)event {
    CGFloat dx = event.scrollingDeltaX;
    // v1.7.5：鼠标滚轮不再要求按 Shift —— 竖向滚动直接映射成横滑，与触控板
    // 双指滑动同一套缓动 + 吸附，一划就挪。触控板横滑本身带 deltaX，不进此分支。
    // 方向口径：滚轮向下 = 向后翻页（露出后面的来源），与「往下滚 = 前进」
    // 的阅读习惯一致；触控板自然滚动下 deltaX 的语义不变。
    if (fabs(dx) < 0.5 && fabs(event.scrollingDeltaY) > 0.5) {
        CGFloat dy = event.scrollingDeltaY;
        if (!event.hasPreciseScrollingDeltas) dy *= 6.0;   // 普通滚轮一格 ≈ 60pt
        dx = dy;
    }
    // 触控板的 deltaX 是「内容移动量」，向左滑为正、应让内容左移 → 偏移增大。
    [self scrollByDelta:dx];
}

#pragma mark Layout helpers
- (NSRect)refreshButtonRect {
    CGFloat w = self.bounds.size.width;
    // EVA：demo 标题栏没有圆钮，刷新命中区收敛到 SYNC ● UNIT 09 文字带
    // （不可见但可点），最右只留 ‹ › × 三枚切角键，右侧不再空 60pt。
    if ([self evaSkinActive]) return NSMakeRect(w - 258, 18, 90, 20);
    return NSMakeRect(w - QIPad - 24, 16, 24, 24);
}
- (NSRect)closeButtonRect {
    if ([self evaSkinActive])
        return NSMakeRect(self.bounds.size.width - 42, 18, 20, 20);
    return NSMakeRect(self.bounds.size.width - QIPad - 60, 16, 24, 24);
}
- (BOOL)closeButtonHovered { return _closeHover; }

#pragma mark v1.6.2 Expiry: geometry / timer / hover state

/// 与 drawProvider 的 dims 首行保持同一坐标系（titleH + 12 + 44 + 70 + 20）。
- (NSRect)expiryRowRectForColumn:(NSUInteger)i {
    CGFloat titleH = (self.bounds.size.width < 560) ? 62 : QITitleHeight;
    // EVA 皮肤的行起点已按 demo 重排，hover 命中区必须跟着走，否则浮层
    // 会落在上一行 / 下一行。非 EVA 保持旧坐标，其他三种皮肤逐像素不变。
    CGFloat rowY = [self evaSkinActive]
                 ? titleH + 12 + QIEvaRowsY + 8
                 : titleH + 12 + 44 + 70 + 20;
    return NSMakeRect([self columnX:i], rowY,
                      [self columnWidth], 16);
}
/// 浮层从到期行上方 7pt 展开，向左扩 7pt、宽度不超过列宽 +14，
/// 并夹在面板安全区内；高度按逐笔条数计算，最多 2 笔 + 构成行。
- (NSRect)expiryPopoverRectForColumn:(NSUInteger)i provider:(QIProvider *)p {
    NSRect row = [self expiryRowRectForColumn:i];
    CGFloat popW = MIN(232, row.size.width + 14);
    CGFloat x = row.origin.x - 7;
    x = MAX(QIPad - 6, MIN(x, self.bounds.size.width - QIPad - popW + 6));
    NSUInteger n = MAX(1, p.expiry.entries.count);
    CGFloat contentH = 14 + n * 33 + 7 + 27 + 12;
    CGFloat bottom = row.origin.y - 7;
    CGFloat minY = (self.bounds.size.width < 560 ? 62 : QITitleHeight) + 4;
    CGFloat y = MAX(minY, bottom - contentH);
    return NSMakeRect(x, y, popW, bottom - y);
}
- (NSRect)expiryDirtyRect {
    if (_hoverExpiryCol < 0 || (NSUInteger)_hoverExpiryCol >= self.providers.count) return NSZeroRect;
    NSUInteger i = (NSUInteger)_hoverExpiryCol;
    QIProvider *p = self.providers[i];
    NSRect row = [self expiryRowRectForColumn:i];
    if (!p.expiry.nearest) return NSInsetRect(row, -8, -6);
    NSRect pop = [self expiryPopoverRectForColumn:i provider:p];
    return NSInsetRect(NSUnionRect(pop, row), -12, -12);
}

/// 按需启停：面板收起 / 离屏探针不建表；浮层打开时 1s（减弱动态效果下 60s），
/// 其余 60s；窗口不可见时自停。展开期间不做逐秒全面板重绘。
- (void)startExpiryTicker:(NSTimeInterval)interval {
    if (!self.window || !self.window.isVisible) return;
    if (_expiryTicker && fabs(_expiryTicker.timeInterval - interval) < 0.01) return;
    [_expiryTicker invalidate];
    _expiryTicker = [NSTimer scheduledTimerWithTimeInterval:interval target:self
                                                   selector:@selector(expiryTick:)
                                                   userInfo:nil repeats:YES];
}
- (void)expiryTick:(NSTimer *)t {
    (void)t;
    if (!self.window || !self.window.isVisible) { [self stopExpiryTicker]; return; }
    if (_hoverExpiryCol >= 0) [self setNeedsDisplayInRect:[self expiryDirtyRect]];
    else [self setNeedsDisplay:YES];
}
- (void)stopExpiryTicker { [_expiryTicker invalidate]; _expiryTicker = nil; }
- (void)resumeExpiryTicker { [self startExpiryTicker:60.0]; }

- (BOOL)expiryPopoverVisible { return _hoverExpiryCol >= 0 && _popAlpha > 0; }
- (BOOL)expiryTickerActive { return _expiryTicker != nil; }

- (void)setExpiryHoverColumn:(NSInteger)index {
    if (index >= (NSInteger)self.providers.count) index = -1;
    if (index >= 0 && !self.providers[index].expiry.nearest) index = -1;
    if (index == _hoverExpiryCol) return;
    NSRect oldDirty = [self expiryDirtyRect];
    _hoverExpiryCol = index;
    _popAnimating = NO;
    if (index >= 0) {
        if (QIReduceMotion()) _popAlpha = 1.0;
        else {
            _popAlpha = 0; _popAnimating = YES; _popStart = [NSDate date];
            [self ensureFXTimer];
        }
        [self startExpiryTicker:QIReduceMotion() ? 60.0 : 1.0];
    } else {
        _popAlpha = 0;
        [self startExpiryTicker:60.0];
    }
    [self setNeedsDisplayInRect:NSUnionRect(oldDirty, [self expiryDirtyRect])];
}

- (NSString *)expiryRowTextForColumn:(NSUInteger)index {
    if (index >= self.providers.count) return @"—";
    QIProvider *p = self.providers[index];
    if (!p.expiry.nearest) return (p.dims.firstObject.count > 1 ? p.dims.firstObject[1] : @"—");
    return QIExpiryRowText(p.expiry, QIExpiryTierFor(p.expiry.nearest),
                           _hoverExpiryCol == (NSInteger)index);
}
- (NSColor *)expiryRowColorForColumn:(NSUInteger)index {
    if (index >= self.providers.count || !self.providers[index].expiry.nearest) return QIInk2();
    QIProvider *p = self.providers[index];
    return QIExpiryColorFor(p.expiry, QIExpiryTierFor(p.expiry.nearest));
}
// v1.6.3：把浮层文字口径暴露给探针，保证「截图里看到的」与「断言校验的」是同一份字符串。
- (NSString *)expiryPopoverEntryTextForColumn:(NSUInteger)index {
    if (index >= self.providers.count) return @"—";
    QIExpiryInfo *info = self.providers[index].expiry;
    QIExpiryEntry *e = info.entries.firstObject;
    return e ? QIExpiryEntryLabel(info, e) : @"—";
}
- (NSString *)expiryPopoverFooterTextForColumn:(NSUInteger)index {
    if (index >= self.providers.count) return @"—";
    return QIExpiryFooterText(self.providers[index].expiry);
}

/// 悬浮浮层：逐笔「时刻 · 来源 | 剩余 / 容量」+ 实时倒计时，末行为 30 天滚出构成。
/// 与 demo 一致向上展开，完全 NSView 自绘、不引入 NSWindow / WebView。
- (void)drawExpiryPopoverForColumn:(NSUInteger)i provider:(QIProvider *)p {
    QIExpiryInfo *info = p.expiry;
    NSRect r = [self expiryPopoverRectForColumn:i provider:p];
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(ctx);
    CGContextSetAlpha(ctx, _popAlpha);
    r.origin.y += (1.0 - _popAlpha) * 6.0;    // 160ms 内上滑 6pt
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:r xRadius:8 yRadius:8];
    [QIColor(0x26, 0x26, 0x2A, 1) setFill]; [bg fill];
    [QIColor(0xFF, 0xFF, 0xFF, 0.14) setStroke];
    bg.lineWidth = 0.8; [bg stroke];

    CGFloat x = r.origin.x + 10, wid = r.size.width - 20;
    CGFloat y = r.origin.y + 12;
    NSColor *cdColor = info.nearest.timeIntervalSinceNow < 3600 ? QIRed() : QIInk3();
    // v1.6.3：跨天档位首行补 MM-dd，今天 / 明天保持短时刻，见 QIExpiryEntryLabel。
    for (QIExpiryEntry *e in info.entries) {
        NSString *left = QIExpiryEntryLabel(info, e);
        NSString *right = [NSString stringWithFormat:@"%@ / %@",
                           QIPopNum(e.remain), QIPopNum(e.capacity)];
        QIDrawFittedTextAligned(left, NSMakeRect(x, y, wid * 0.60, 14),
                                9.5, 8.0, QIInk2(), NSTextAlignmentLeft);
        QIDrawText(right, NSMakeRect(x + wid * 0.58, y, wid * 0.42, 14),
                   [NSFont systemFontOfSize:9.5], QIInk(), NSTextAlignmentRight);
        QIDrawText(QICountdownText(e.date), NSMakeRect(x, y + 14, wid, 13),
                   [NSFont systemFontOfSize:9], cdColor, NSTextAlignmentRight);
        y += 33;
    }
    [QIHair() setFill];
    NSRectFill(NSMakeRect(x, y, wid, 1));
    y += 7;
    NSString *start = QIExpiryFooterText(info);
    QIDrawText(start, NSMakeRect(x, y, wid * 0.60, 14),
               [NSFont systemFontOfSize:9.5], QIInk2(), NSTextAlignmentLeft);
    QIDrawText(QIPopNum(info.rollout30), NSMakeRect(x + wid * 0.58, y, wid * 0.42, 14),
               [NSFont systemFontOfSize:9.5], QIInk(), NSTextAlignmentRight);
    double pct = info.totalCredits > 0 ? info.rollout30 / info.totalCredits * 100.0 : 0;
    NSString *pctText = [NSString stringWithFormat:@"占当前剩余 %.0f%%", pct];
    if (info.totalPackages > 0)
        pctText = [pctText stringByAppendingFormat:@" · %lu 个包",
                   (unsigned long)info.totalPackages];
    NSString *sub = info.extraCount > 0
        ? [pctText stringByAppendingFormat:@" · 另有 %lu 笔", (unsigned long)info.extraCount]
        : pctText;
    QIDrawText(sub, NSMakeRect(x, y + 14, wid, 13),
               [NSFont systemFontOfSize:9], QIInk3(), NSTextAlignmentRight);
    CGContextRestoreGState(ctx);
}

#pragma mark Drawing

- (void)drawRect:(NSRect)dirtyRect {
    NSRect b = self.bounds;
    CGFloat w = NSWidth(b), h = NSHeight(b);
    [[NSColor clearColor] setFill];
    NSRectFill(b);

    // 背景样式四选一，默认经典纯黑。优先级：
    //   backgroundStyleOverride（四态探针）> frostedGlassOverride（旧二态探针）
    //   > QICurrentBackgroundStyle()（设置窗口 / QI_THEME / 兼容旧开关）
    QIBackgroundStyle style = QICurrentBackgroundStyle();
    if (self.frostedGlassOverride) {
        style = self.frostedGlassOverride.boolValue
              ? QIBackgroundStyleGlass : QIBackgroundStyleClassicBlack;
    }
    if (self.backgroundStyleOverride) {
        NSInteger v = self.backgroundStyleOverride.integerValue;
        style = (v == 1) ? QIBackgroundStyleDarkFrost
              : (v == 2) ? QIBackgroundStyleGlass
              : (v == 3) ? QIBackgroundStyleEVA
                         : QIBackgroundStyleClassicBlack;
    }
    switch (style) {
        case QIBackgroundStyleGlass:      QIDrawFrostedGlass(b); break;
        case QIBackgroundStyleDarkFrost:  QIDrawDarkFrost(b);    break;
        case QIBackgroundStyleEVA:        QIDrawEVA(b);          break;
        default:                          QIDrawClassicBlack(b);  break;
    }

    // 验收钩子：QI_BG_ONLY=1 时只画玻璃背景、不画任何内容，生成可与 demo
    // 逐像素对比的纯背景图。只在 QI_PROBE 截图流程里用，正式运行不受影响。
    if (NSProcessInfo.processInfo.environment[@"QI_BG_ONLY"]) return;

    BOOL compact = w < 560;
    CGFloat titleH = compact ? 62 : QITitleHeight;

    // ---- 标题栏 ----
    BOOL evaTitle = (style == QIBackgroundStyleEVA);
    if (evaTitle) {
        // demo 的 .nerv：28×28 六边形实心荧光绿 + 8px 等宽 "NERV"。
        QIEvaHex(NSMakeRect(QIPad, 8, 28, 28), YES);
        QIDrawTextVCentered(@"NERV", NSMakeRect(QIPad, 8, 28, 28),
                            [NSFont monospacedSystemFontOfSize:8 weight:NSFontWeightBold],
                            QIColor(0x0A, 0x0F, 0x04, 1), NSTextAlignmentCenter);
        // demo 的 .titles：h1 与 sub 两行，h1 14px/800 字距 2px 带光晕。
        NSRect tr = NSMakeRect(QIPad + 38, 6, 300, 18);
        NSFont *tf = [NSFont systemFontOfSize:14 weight:NSFontWeightHeavy];
        [NSGraphicsContext saveGraphicsState];
        NSShadow *tg = [NSShadow new];
        tg.shadowColor = [QIEvaLime() colorWithAlphaComponent:0.45];
        tg.shadowBlurRadius = 8; tg.shadowOffset = NSZeroSize;
        [tg set];
        QIDrawText(compact ? @"额度总览" : @"AI 额度总览", tr, tf, QIEvaLime(), NSTextAlignmentLeft);
        [NSGraphicsContext restoreGraphicsState];
        NSString *sub = [self titleStatusText];
        NSColor *subColor = [QIEvaInk3() colorWithAlphaComponent:0.95];
        if (sub.length) {
            if (_refreshBusy) subColor = QIEvaCyan();
            else if (_showRefreshResult) subColor = self.refreshAllLive ? QIEvaCyan() : QIEvaAmber();
        } else {
            // v1.8.16：版本号取运行 bundle，避免写死值误导「是否真的发版」。
            NSString *ver = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
            sub = [NSString stringWithFormat:@"QUOTA ISLAND // MAGI TERMINAL · SYS.VER %@", ver];
        }
        QIDrawText(sub, NSMakeRect(QIPad + 38, 24, 360, 14),
                   [NSFont monospacedSystemFontOfSize:7.5 weight:NSFontWeightRegular],
                   subColor, NSTextAlignmentLeft);
        // demo 的 .sysline：SYNC ● / UNIT 09，紧贴圆点左侧，8px 等宽。
        NSRect sr = [self pageControlRect];
        CGFloat sysX = NSMinX(sr) - 97;   // 840pt 面板 → x=581，与 demo 一致
        if (!compact && [self maxScrollOffset] > 0) {
            QIDrawText(@"SYNC", NSMakeRect(sysX, 16, 30, 14),
                       [NSFont monospacedSystemFontOfSize:8 weight:NSFontWeightRegular],
                       QIEvaInk2(), NSTextAlignmentLeft);
            [[QIEvaLime() colorWithAlphaComponent:0.9] setFill];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(sysX + 34, 19, 6, 6)] fill];
            QIDrawText(@"UNIT", NSMakeRect(sysX + 46, 16, 28, 14),
                       [NSFont monospacedSystemFontOfSize:8 weight:NSFontWeightRegular],
                       QIEvaInk2(), NSTextAlignmentLeft);
            QIDrawText([NSString stringWithFormat:@"%02lu", (unsigned long)self.providers.count],
                       NSMakeRect(sysX + 74, 16, 22, 14),
                       [NSFont monospacedSystemFontOfSize:8 weight:NSFontWeightMedium],
                       QIEvaLime(), NSTextAlignmentLeft);
        }
    } else {
        QIDrawText(compact ? @"额度总览" : @"AI 额度总览",
                   NSMakeRect(QIPad, 16, compact ? 110 : 150, 24),
                   [NSFont systemFontOfSize:compact ? 13 : 15 weight:NSFontWeightSemibold],
                   QIInk(), NSTextAlignmentLeft);
        if (!compact) {
            // v1.7.6：移除标题栏「只读」徽章 —— App 从 v1.5 起就只做服务端只读，
            // 这枚徽章是常驻的事实陈述，对用户没有任何操作含义，反而占标题位。
            // 只读边界仍在设置与文档里说明。
            NSString *sub = [self titleStatusText];
            if (sub.length) {
                NSColor *subColor = QIInk3();
                if (_refreshBusy) subColor = QIBlue();
                else if (_showRefreshResult) subColor = self.refreshAllLive ? QITeal() : QIOrange();
                QIDrawText(sub, NSMakeRect(QIPad + 128, 20, 360, 18),
                           [NSFont systemFontOfSize:10], subColor, NSTextAlignmentLeft);
            }
        }
    }

    // v1.7.0 横滑分页控件：N 枚小圆点 + 左右箭头（5 源 2 点 / 6 源 3 点）。
    // 只在内容超出视口时出现，放在关闭按钮左侧，与标题、刷新/关闭按钮不重叠。
    if (!compact && [self maxScrollOffset] > 0) {
        NSRect pc = [self pageControlRect];
        NSUInteger cnt = [self pageCount];
        NSUInteger page = [self currentPage];
        NSColor *dim = [QIInk3() colorWithAlphaComponent:0.75];
        NSColor *bright = QIInk2();
        // 箭头：首 / 末页对应的方向压暗，给出明确的可操作反馈。
        // EVA 下按 demo 的 .kbd 画切角方框，尺寸沿用命中区避免改交互。
        if (evaTitle) {
            NSRect boxes[2] = {[self pageLeftRect], [self pageRightRect]};
            NSString *glyphs[2] = {@"‹", @"›"};
            BOOL active[2] = {page > 0, page < cnt - 1};
            for (int k = 0; k < 2; k++) {
                NSRect kb = NSInsetRect(boxes[k], 0, 0);
                [[NSColor colorWithCalibratedWhite:1 alpha:0.02] setFill];
                [QIEvaCutPath(kb, 4) fill];
                // demo 的 .kbd：1px solid var(--line)（lime .16）、11px 等宽字。
                QIEvaClipBorder(kb, 4, [QIEvaLime() colorWithAlphaComponent:0.16]);
                QIDrawTextVCentered(glyphs[k], kb,
                                    [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular],
                                    active[k] ? QIEvaInk2() : QIEvaInk3(), NSTextAlignmentCenter);
            }
        } else {
            QIDrawTextVCentered(@"‹", [self pageLeftRect],
                                [NSFont systemFontOfSize:15 weight:NSFontWeightRegular],
                                page == 0 ? dim : bright, NSTextAlignmentCenter);
            QIDrawTextVCentered(@"›", [self pageRightRect],
                                [NSFont systemFontOfSize:15 weight:NSFontWeightRegular],
                                page >= cnt - 1 ? dim : bright, NSTextAlignmentCenter);
        }
        // 圆点整体居中：2 点时 cx = mid-7 / mid+7（与旧版逐像素一致），
        // 3 点时 mid-14 / mid / mid+14，仍落在两个箭头之间的 44pt 内。
        CGFloat dotStep = evaTitle ? 7.0 : 14.0;
        CGFloat firstCx = NSMidX(pc) - (cnt - 1) * dotStep / 2.0;
        for (NSUInteger i = 0; i < cnt; i++) {
            CGFloat cx = firstCx + i * dotStep;
            NSRect dot = evaTitle
                ? NSMakeRect(cx - 2.5, NSMidY(pc) - 2.5, 5, 5)
                : NSMakeRect(cx - 3, NSMidY(pc) - 3, 6, 6);
            if (evaTitle) {
                NSColor *c = i == page ? QIEvaLime()
                                       : [QIEvaInk3() colorWithAlphaComponent:0.55];
                [c setFill];
                if (i == page) {
                    NSShadow *g = [NSShadow new];
                    g.shadowColor = [QIEvaLime() colorWithAlphaComponent:0.9];
                    g.shadowBlurRadius = 6; g.shadowOffset = NSZeroSize;
                    [NSGraphicsContext saveGraphicsState]; [g set];
                    [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
                    [NSGraphicsContext restoreGraphicsState];
                } else {
                    [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
                }
            } else {
                [(i == page ? QIBlue() : [QIInk3() colorWithAlphaComponent:0.42]) setFill];
                [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
            }
        }
    }

    // v1.6.5 关闭按钮：默认只有一枚细线 ×，极淡、不抢刷新钮的视觉权重；
    // hover / 按下才浮出圆形淡底并提亮 ×。不用红色，避免「危险 / 退出」误读。
    // EVA 皮肤按 demo 的 .kbd.x：20×20 切角方框、极淡底、红色描边与红字。
    NSRect cb = [self closeButtonRect];
    if (evaTitle) {
        NSRect kb = cb;   // EVA 命中区本身就是 demo 的 20×20 .kbd
        [[NSColor colorWithCalibratedWhite:1 alpha:0.02] setFill];
        [QIEvaCutPath(kb, 4) fill];
        QIEvaClipBorder(kb, 4, [QIEvaRed() colorWithAlphaComponent:0.30]);
        QIDrawTextVCentered(@"×", kb,
                            [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular],
                            QIEvaRed(), NSTextAlignmentCenter);
    } else {
    CGFloat bgA = _closePressed ? 0.16 : (_closeHover ? 0.10 : 0.0);
    if (bgA > 0) {
        [[[NSColor whiteColor] colorWithAlphaComponent:bgA] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:cb] fill];
    }
    NSColor *xColor = _closePressed ? QIInk() :
                      (_closeHover ? [QIInk() colorWithAlphaComponent:0.90] :
                                     [QIInk2() colorWithAlphaComponent:0.72]);
    CGFloat arm = 4.0;   // × 半长，24pt 圆钮内留足呼吸
    NSPoint ctr = NSMakePoint(NSMidX(cb), NSMidY(cb));
    NSBezierPath *x = [NSBezierPath bezierPath];
    [x moveToPoint:NSMakePoint(ctr.x - arm, ctr.y - arm)];
    [x lineToPoint:NSMakePoint(ctr.x + arm, ctr.y + arm)];
    [x moveToPoint:NSMakePoint(ctr.x + arm, ctr.y - arm)];
    [x lineToPoint:NSMakePoint(ctr.x - arm, ctr.y + arm)];
    [xColor setStroke];
    x.lineWidth = 1.4;
    x.lineCapStyle = NSLineCapStyleRound;
    [x stroke];
    }

    // 刷新圆钮：常态 / 按下 / 进行中 / 结果，四态都有明确视觉差异。
    // EVA 皮肤的 demo 标题栏只有 ‹ › × 三枚切角键，没有圆形按钮，因此这里
    // 不绘制圆钮；命中区仍保留，自动刷新与设置里的刷新入口不受影响。
    NSRect rb = NSOffsetRect([self refreshButtonRect], _magnetOffset.x, _magnetOffset.y);
    if (!evaTitle) {
    NSColor *btnBG = QIBadge();
    NSColor *btnFG = QIInk2();
    if (_refreshBusy || _refreshPressed) { btnBG = QIBlue(); btnFG = QIInk(); }
    else if (_showRefreshResult) {
        btnBG = self.refreshAllLive ? QITeal() : QIOrange();
        btnFG = QIPanelBG();
    }
    [btnBG setFill];
    [[NSBezierPath bezierPathWithOvalInRect:rb] fill];
    if (_refreshBusy) {
        // 轻量旋转弧：只在进行中的几秒内重绘，不常驻定时器。
        CGFloat start = -90.0 + self.refreshPhase * 360.0;
        NSBezierPath *arc = [NSBezierPath bezierPath];
        [arc appendBezierPathWithArcWithCenter:NSMakePoint(NSMidX(rb), NSMidY(rb))
                                        radius:9 startAngle:start endAngle:start + 100
                                       clockwise:NO];
        [QIInk() setStroke];
        arc.lineWidth = 2.0;
        arc.lineCapStyle = NSLineCapStyleRound;
        [arc stroke];
    } else {
        NSString *glyph = @"↻";
        if (_showRefreshResult) glyph = self.refreshAllLive ? @"✓" : @"!";
        QIDrawTextVCentered(glyph, rb,
                            [NSFont systemFontOfSize:_showRefreshResult ? 14 : 15
                                              weight:NSFontWeightSemibold],
                            btnFG, NSTextAlignmentCenter);
    }
    }   // !evaTitle

    // v1.6.1 点击涟漪：改成「扩散环 + 溢出圆钮」。旧版实心白圆 180ms 就被
    // 12pt 半径的圆钮裁满，之后只剩整块淡出；按下态亮蓝底又把白色对比度
    // 吃掉一半（实测可见度 0.56 倍），真机几乎看不见。现在环从触点扩到 20pt、
    // 画到圆钮之外，加深色衬底描边保证蓝底上也清晰；前 0.12s 在圆钮内补一层
    // 高亮作为即时按下反馈。仍是 0.55s 一次性、无常驻循环。
    if (_rippleActive && !evaTitle) {
        CGFloat t = MIN(1.0, _rippleProgress);
        // 前 0.10 淡入、中段保持峰值、末 0.30 淡出。线性衰减会让「环刚溢出
        // 圆钮、最该被看见」的中后期反而最暗，那正是旧版不明显的另一个原因。
        CGFloat fade = MIN(1.0, t / 0.10) * MIN(1.0, (1.0 - t) / 0.30);
        CGFloat r = 3 + t * 17;                 // 3pt → 20pt，后段明显溢出圆钮
        NSBezierPath *ringPath = [NSBezierPath bezierPathWithOvalInRect:
                                  NSMakeRect(_rippleAt.x - r, _rippleAt.y - r,
                                            r * 2, r * 2)];
        if (t < 0.22) {
            [NSGraphicsContext saveGraphicsState];
            [[NSBezierPath bezierPathWithOvalInRect:rb] addClip];
            [[[NSColor whiteColor] colorWithAlphaComponent:0.30 * (1 - t / 0.22)] setFill];
            NSRectFill(rb);
            [NSGraphicsContext restoreGraphicsState];
        }
        [[[NSColor blackColor] colorWithAlphaComponent:0.38 * fade] setStroke];
        ringPath.lineWidth = 4.5;
        [ringPath stroke];                      // 深色衬底，亮蓝底上也能勾出边界
        [[[NSColor whiteColor] colorWithAlphaComponent:0.92 * fade] setStroke];
        ringPath.lineWidth = 2.2;
        [ringPath stroke];
    }

    if (evaTitle) {
        QIEvaFill(NSMakeRect(0, titleH - 1, w, 1),
                  [QIEvaLime() colorWithAlphaComponent:0.16]);
    } else {
        [QIHair() setFill];
        NSRectFill(NSMakeRect(0, titleH - 1, w, 1));
    }

    // ---- 列（v1.6.7：内容可横向平移，超出视口的部分一律裁掉）----
    NSUInteger n = self.providers.count;
    CGFloat colW = [self columnWidth];
    BOOL narrow = colW < QINarrowColumn;
    [NSGraphicsContext saveGraphicsState];
    NSRectClip([self columnClipRect]);
    if (n == 0) {
        QIDrawText(@"没有启用的来源 · 可在设置中开启",
                   NSMakeRect(0, titleH + 100, w, 30),
                   [NSFont systemFontOfSize:13], QIInk3(), NSTextAlignmentCenter);
    }
    for (NSUInteger i = 0; i < n; i++) {
        [self drawProvider:self.providers[i] atX:[self columnX:i] y:titleH + 12
                     width:colW narrow:narrow
                    dimmed:(_dragging && (NSInteger)i == _dragFrom)
                     index:i eva:(style == QIBackgroundStyleEVA)];
    }

    // 拖拽插入线：与列同一坐标系，必须减掉当前偏移。
    if (_dragging && _dragInsert >= 0) {
        CGFloat x = [self columnX:(NSUInteger)_dragInsert] - QIGap / 2;
        if (_dragInsert == (NSInteger)n)
            x = [self columnX:n - 1] + colW + QIGap / 2;
        [QIBlue() setFill];
        NSRectFill(NSMakeRect(x - 1, titleH + 8, 2, h - titleH - QIFooterHeight - 16));
        NSString *tip = [NSString stringWithFormat:@"第 %ld 位", (long)_dragInsert + 1];
        NSRect tipR = NSMakeRect(x - 28, titleH + 12, 56, 20);
        [QIBlue() setFill];
        [[NSBezierPath bezierPathWithRoundedRect:tipR xRadius:5 yRadius:5] fill];
        QIDrawTextVCentered(tip, tipR, [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold],
                            [NSColor whiteColor], NSTextAlignmentCenter);
    }
    [NSGraphicsContext restoreGraphicsState];

    // v1.6.7：细滚动位置条（仅可横滑时出现）。放在列区底部，2pt 高、
    // 不遮盖任何文字；thumb 宽度 = 视口占内容比例，位置随偏移移动，
    // 比圆点更能让用户感知「还有一张卡片在右边」。
    CGFloat maxScroll = [self maxScrollOffset];
    if (maxScroll > 0 && !evaTitle) {
        CGFloat trackX = QIPad, trackW = w - 2 * QIPad;
        CGFloat trackY = h - QIFooterHeight - 9;
        [[QITrack() colorWithAlphaComponent:0.85] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(trackX, trackY, trackW, 2)
                                        xRadius:1 yRadius:1] fill];
        CGFloat contentW = QIContentWidthForCount(n);
        CGFloat thumbW = MAX(28, trackW * (w / contentW));
        CGFloat ratio = MAX(0, MIN(1, maxScroll > 0 ? _scrollX / maxScroll : 0));
        CGFloat thumbX = trackX + (trackW - thumbW) * ratio;
        [[QIBlue() colorWithAlphaComponent:0.75] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(thumbX, trackY, thumbW, 2)
                                        xRadius:1 yRadius:1] fill];
    }

    // ---- 页脚 ----
    if (evaTitle) {
        QIEvaFill(NSMakeRect(0, h - QIFooterHeight, w, 1),
                  [QIEvaLime() colorWithAlphaComponent:0.16]);
    } else {
        [QIHair() setFill];
        NSRectFill(NSMakeRect(0, h - QIFooterHeight, w, 1));
    }
    // v1.6.9 文案去重：页脚左是 statusLine 的唯一落点；页脚右常态留白，
    // 不再重复标题栏那枚「只读」徽章的语义。
    BOOL hasDown = [(self.statusLine ?: @"") containsString:@"数据不可用"];
    NSString *foot = [self footerLeftText];
    NSString *right = [self footerRightText];
    if (evaTitle) {
        // demo 的 .footbar：▸ HH:mm SYNC · ALL 09 UNITS ONLINE，8px 等宽。
        // .sync b 是 --cyan（时间），右侧「最近临期 <b>…</b>」的 b 是 --lime。
        CGFloat footY = h - QIFooterHeight + 9;
        NSFont *footFont = [NSFont monospacedSystemFontOfSize:8 weight:NSFontWeightRegular];
        QIDrawText(@"▸", NSMakeRect(QIPad, footY, 12, 14),
                   [NSFont monospacedSystemFontOfSize:9 weight:NSFontWeightRegular],
                   QIEvaCyan(), NSTextAlignmentLeft);
        // statusLine 形如「13:41 同步」，取空格前的时间段。
        NSString *sl = self.statusLine ?: @"";
        NSString *sync = [[sl componentsSeparatedByString:@" "].firstObject
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (sync.length != 5) sync = nil;
        NSString *time = sync ?: @"--:--";
        CGFloat timeW = [time sizeWithAttributes:@{NSFontAttributeName: footFont}].width + 6;
        QIDrawText(time, NSMakeRect(QIPad + 14, footY, timeW, 14),
                   footFont, QIEvaCyan(), NSTextAlignmentLeft);
        NSString *rest = [NSString stringWithFormat:@"SYNC · ALL %02lu UNITS ONLINE",
                          (unsigned long)self.providers.count];
        QIDrawText(rest, NSMakeRect(QIPad + 14 + timeW, footY,
                                    w * 0.40 - 14 - timeW, 14),
                   footFont, QIEvaInk3(), NSTextAlignmentLeft);
        if (right.length) {
            NSRect rr = NSMakeRect(w * 0.42, footY, w * 0.58 - QIPad, 14);
            NSString *prefix = @"最近临期 · ";
            NSString *detail = [right hasPrefix:prefix]
                ? [right substringFromIndex:prefix.length] : right;
            CGFloat dw = MIN(NSWidth(rr) - 60,
                             [detail sizeWithAttributes:@{NSFontAttributeName: footFont}].width + 3);
            QIDrawText(detail, NSMakeRect(NSMaxX(rr) - dw, footY, dw, 14),
                       footFont, QIEvaLime(), NSTextAlignmentRight);
            QIDrawText(@"最近临期 ", NSMakeRect(NSMinX(rr), footY,
                                                NSWidth(rr) - dw, 14),
                       footFont, QIEvaInk3(), NSTextAlignmentRight);
        }
    } else {
        NSColor *footColor = hasDown ? QIOrange() : QISmallInk();
        if (_refreshBusy) footColor = QIBlue();
        else if (_showRefreshResult && self.refreshDetail.length)
            footColor = self.refreshAllLive ? QITeal() : QIOrange();
        QIDrawText(foot, NSMakeRect(QIPad, h - QIFooterHeight + 6, w * 0.34, 16),
                   [NSFont systemFontOfSize:10], footColor, NSTextAlignmentLeft);
        if (right.length)
            // v1.8.9：「最近临期」可能较长，右侧从 1/3 宽起并自适应缩字号，避免溢出。
            QIDrawFittedText(right, NSMakeRect(w * 0.34, h - QIFooterHeight + 6,
                                               w * 0.66 - QIPad, 16),
                             10, 8.5, QIInk2());
    }
    // v1.6.2：浮层最后画，保证盖在列内容之上（与 demo 的 tooltip 行为一致）。
    if (_hoverExpiryCol >= 0 && _popAlpha > 0 && (NSUInteger)_hoverExpiryCol < n) {
        QIProvider *p = self.providers[(NSUInteger)_hoverExpiryCol];
        if (p.expiry.nearest)
            [self drawExpiryPopoverForColumn:(NSUInteger)_hoverExpiryCol provider:p];
    }
}

- (void)drawProvider:(QIProvider *)p atX:(CGFloat)x y:(CGFloat)y width:(CGFloat)w
              narrow:(BOOL)narrow dimmed:(BOOL)dimmed index:(NSUInteger)index eva:(BOOL)eva {
    CGFloat alpha = dimmed ? 0.3 : 1.0;
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    CGContextSetAlpha(ctx, alpha);

    BOOL unavailable = (p.state == QIStateUnavailable || p.state == QIStatePending || !p.value.length);
    BOOL cached = (p.state == QIStateCached);
    // demo 的 --c 是按槽位固定的皮肤识别色，不能沿用旧调色板按来源取值，
    // 否则 U-01 会变蓝、U-04 会变橙。状态语义由底部 badge 独立承载。
    NSColor *accent = eva ? QIEvaSlotAccent(index) : QIEffectiveAccent(p);
    if (eva && unavailable)                  accent = QIEvaInk3();
    else if (eva && cached)                  accent = QIEvaAmber();
    else if (eva && p.state == QIStateCritical) accent = QIEvaRed();

    // EVA：顶边 1px 细线，左段 38% 同色亮条 + 辉光；demo 的 .unit / .unit::before。
    // demo 的 border-top 就在 unit 顶边 y，不是提前 10pt。
    CGFloat stripY = eva ? y - 1 : y - 10;
    NSRect strip = NSMakeRect(x, stripY, w, eva ? 1 : 2);
    if (eva) {
        [NSGraphicsContext saveGraphicsState];
        NSShadow *glow = [NSShadow new];
        glow.shadowColor = [accent colorWithAlphaComponent:0.75];
        glow.shadowBlurRadius = 8; glow.shadowOffset = NSZeroSize;
        [glow set];
        [accent setFill]; NSRectFill(strip);
        [NSGraphicsContext restoreGraphicsState];
        [accent setFill];
        NSRectFill(NSMakeRect(x, stripY, w * 0.38, 2));
    } else {
        [accent setFill];
        [[NSBezierPath bezierPathWithRoundedRect:strip xRadius:1 yRadius:1] fill];
    }

    // EVA：UNIT 编号实心荧光绿块 + 深色字，对应 demo 的 .u-code。
    CGFloat nameDX = 0;
    if (eva) {
        NSString *code = [NSString stringWithFormat:@"U-%02lu", (unsigned long)(index + 1)];
        NSRect cr = NSMakeRect(x, y + 4, 30, 14);   // .u-code 在 22px head 里垂直居中
        [accent setFill]; NSRectFill(cr);
        QIDrawTextVCentered(code, cr, [NSFont monospacedSystemFontOfSize:8 weight:NSFontWeightBold],
                            QIColor(0x08, 0x0C, 0x06, 1), NSTextAlignmentCenter);
        nameDX = 34;
    }

    // 来源名 + badge（v1.5.4：字号不随列变窄而缩水）
    QIDrawText(p.name, NSMakeRect(x + nameDX, y + (eva ? 2 : 0),
                                  w - 52 - nameDX, eva ? 18 : 20),
               [NSFont systemFontOfSize:narrow ? 13 : 14 weight:eva ? NSFontWeightBold : NSFontWeightSemibold],
               eva ? QIEvaInk() : QIInk(), NSTextAlignmentLeft);
    if (p.badge.length) {
        NSRect br = NSMakeRect(x + w - (narrow ? 44 : 48), y + (eva ? 4 : 1),
                               narrow ? 42 : 46, eva ? 14 : 17);
        if (eva) {
            // demo 的 .u-region：荧光描边细框、无填充、等宽 8px。
            [[accent colorWithAlphaComponent:0.85] setStroke];
            NSBezierPath *bp = [NSBezierPath bezierPathWithRect:NSInsetRect(br, 0.5, 0.5)];
            bp.lineWidth = 1; [bp stroke];
            QIDrawTextVCentered(p.badge, br, [NSFont monospacedSystemFontOfSize:8
                                                                       weight:NSFontWeightRegular],
                                accent, NSTextAlignmentCenter);
        } else {
            [QIBadge() setFill];
            [[NSBezierPath bezierPathWithRoundedRect:br xRadius:5 yRadius:5] fill];
            QIDrawTextVCentered(p.badge, br, [NSFont systemFontOfSize:narrow ? 9 : 9.5],
                                accent, NSTextAlignmentCenter);
        }
    }
    // 拖拽手柄（EVA 下隐藏，demo 无此元素，横滑仍可用）
    if (!eva) {
        [QIInk3() setFill];
        for (int r = 0; r < 3; r++) for (int c = 0; c < 2; c++) {
            NSRectFill(NSMakeRect(x + w - 16 + c * 6, y + 26 + r * 6, 2.5, 2.5));
        }
    }
    QIDrawText(p.plan, NSMakeRect(x, y + (eva ? QIEvaRoleY : 22), w - 60, 15),
               eva ? [NSFont monospacedSystemFontOfSize:9.5 weight:NSFontWeightRegular]
                   : [NSFont systemFontOfSize:narrow ? 9.5 : 10],
               eva ? QIEvaInk3() : QISmallInk(), NSTextAlignmentLeft);

    // 主数值 + 单位（v1.5.4）
    // 参考用户给的展开图：单位不再是角落里的小字，% 与主数值同一视觉量级，
    // 中文/长单位也放大到主数值约 0.55 倍。按「数字 + 单位」总宽自适应，
    // 列收窄后既不压没字也不截断（主数值下限 21pt）。
    CGFloat heroY = y + (eva ? QIEvaHeroY : 44);
    if (unavailable) {
        QIDrawText(@"数据不可用",
                   NSMakeRect(x, heroY + 4, w, 30),
                   [NSFont systemFontOfSize:narrow ? 15 : 17 weight:NSFontWeightMedium],
                   QIRose(), NSTextAlignmentLeft);
    } else {
        // EVA 按 demo 的 .u-value：等宽 30px/700、单位 12px/600、字距收紧。
        CGFloat heroSize = eva ? 30 : (narrow ? 28 : 34);
        BOOL shortUnit = (p.unit.length <= 1);          // "%" 等单字符单位
        CGFloat unitBase = eva ? 12 : (shortUnit ? heroSize * 0.78 : (narrow ? 16 : 19));
        NSFont *unitFont = eva
            ? [NSFont monospacedSystemFontOfSize:unitBase weight:NSFontWeightSemibold]
            : [NSFont systemFontOfSize:unitBase weight:NSFontWeightMedium];
        CGFloat unitW = [p.unit sizeWithAttributes:@{NSFontAttributeName: unitFont}].width + 3;
        CGFloat gap = eva ? 5 : 6;
        CGFloat availNum = w - gap - unitW;

        NSFont *hero = eva
            ? [NSFont monospacedSystemFontOfSize:heroSize weight:NSFontWeightBold]
            : [NSFont monospacedDigitSystemFontOfSize:heroSize weight:NSFontWeightLight];
        NSString *num = p.value;
        if (_decodeActive) num = QIDecodedText(num, _decodeProgress);   // v1.6 解码动画中间帧
        // QIEvaGlowText 带 -1px 字距，量宽时必须扣掉，否则单位会被推远 8pt。
        CGFloat kernAdj = eva ? MAX(0.0, (CGFloat)num.length - 1) : 0.0;
        CGFloat numW = [num sizeWithAttributes:@{NSFontAttributeName: hero}].width + 3 - kernAdj;
        if (numW > availNum && availNum > 40) {
            heroSize = MAX(21.0, floor(heroSize * availNum / numW));
            hero = eva ? [NSFont monospacedSystemFontOfSize:heroSize weight:NSFontWeightBold]
                       : [NSFont monospacedDigitSystemFontOfSize:heroSize weight:NSFontWeightLight];
            numW = [num sizeWithAttributes:@{NSFontAttributeName: hero}].width + 3 - kernAdj;
        }
        numW = MIN(numW, w);
        CGFloat numH = heroSize + 10;
        NSRect numR = NSMakeRect(x, heroY, numW, numH);
        if (eva)
            QIEvaGlowText(num, numR, hero, QIEvaInk(),
                          [accent colorWithAlphaComponent:0.55], NSTextAlignmentLeft);
        else
            QIDrawText(num, numR, hero, QIInk(), NSTextAlignmentLeft);
        // 单位垂直居中于数字高度：短单位基线贴近数字基线，长单位略下移。
        NSRect unitR = NSMakeRect(x + numW + gap, heroY + (shortUnit ? 0 : 3),
                                  MAX(unitW, w - numW - gap), numH);
        QIDrawTextVCentered(p.unit, unitR, unitFont, accent, NSTextAlignmentLeft);
    }
    QIDrawText(p.caption, NSMakeRect(x, eva ? (y + QIEvaCapY) : (heroY + 46), w, 17),
               eva ? [NSFont monospacedSystemFontOfSize:9.5 weight:NSFontWeightRegular]
                   : [NSFont systemFontOfSize:narrow ? 10.5 : 11],
               eva ? (unavailable ? QIEvaRed() : (cached ? QIEvaAmber() : accent))
                   : (unavailable ? QIRose() : (cached ? QIOrange() : accent)),
               NSTextAlignmentLeft);

    // 进度条（剩余比例）。EVA 严格按 demo：
    //   .bar          height 6px / rgba(255,255,255,.06) / 直角
    //   .bar i        background var(--c) / box-shadow 0 0 9px var(--c)
    //   .bar i::after repeating-linear-gradient 90deg：0-7px 透明、7-9px 黑 .32
    CGFloat barY = eva ? (y + QIEvaBarY) : (heroY + 70);
    NSRect track = NSMakeRect(x, barY, w, eva ? 6 : 7);
    if (eva) {
        QIEvaFill(track, [NSColor colorWithCalibratedWhite:1 alpha:0.06]);
    } else {
        [QITrack() setFill];
        [[NSBezierPath bezierPathWithRoundedRect:track xRadius:3.5 yRadius:3.5] fill];
    }
    if (!unavailable) {
        CGFloat fillW = MAX(0, MIN(w, w * p.remainPercent / 100.0));
        if (fillW > 0) {
            NSRect fillR = NSMakeRect(x, barY, fillW, NSHeight(track));
            if (eva) {
                // .bar 有 overflow:hidden，.bar i 的 box-shadow 被裁在条内，
                // 不会向上下溢出光晕。这里铺纯色 + 右端 9pt 内收柔光。
                QIEvaFill(fillR, accent);
                CGFloat glowW = MIN(9.0, w - fillW);
                if (glowW > 0.5) {
                    NSGradient *g = [[NSGradient alloc] initWithColors:@[
                        [accent colorWithAlphaComponent:0.45],
                        [accent colorWithAlphaComponent:0.0]
                    ]];
                    [g drawInRect:NSMakeRect(NSMaxX(fillR), barY, glowW, 6) angle:0];
                }
                // 竖向暗纹（不是斜纹）：7pt 透明 / 2pt 黑 .32，周期 9pt。
                [NSGraphicsContext saveGraphicsState];
                [[NSBezierPath bezierPathWithRect:fillR] addClip];
                for (CGFloat sx = x + 7; sx < NSMaxX(fillR); sx += 9)
                    QIEvaFill(NSMakeRect(sx, barY, 2, NSHeight(fillR)),
                              [NSColor colorWithCalibratedWhite:0 alpha:0.32]);
                [NSGraphicsContext restoreGraphicsState];
            } else {
                [(cached ? [accent colorWithAlphaComponent:0.62] : accent) setFill];
                [[NSBezierPath bezierPathWithRoundedRect:fillR xRadius:3.5 yRadius:3.5] fill];
            }
        }
        if (cached && !eva) {   // 缓存态叠一层虚线轮廓，明确「非实时」
            CGFloat dash[2] = {3, 3};
            NSBezierPath *d = [NSBezierPath bezierPathWithRoundedRect:track xRadius:3.5 yRadius:3.5];
            [d setLineDash:dash count:2 phase:0];
            [accent setStroke]; [d stroke];
        }
    } else {
        CGFloat dash[2] = {3, 3};
        NSBezierPath *d = eva ? [NSBezierPath bezierPathWithRect:track]
                              : [NSBezierPath bezierPathWithRoundedRect:track xRadius:3.5 yRadius:3.5];
        [d setLineDash:dash count:2 phase:0];
        [(eva ? QIRed() : QIRose()) setStroke]; [d stroke];
    }

    // 4 组维度。EVA 按 demo 的 .rows：行高 23.7、padding 4px 0、
    // border-bottom 1px dashed rgba(255,255,255,.055)、值用等宽字体。
    CGFloat dy = eva ? (y + QIEvaRowsY) : (barY + 20);
    BOOL hasNote = unavailable || p.showNote || (cached && p.note.length);
    CGFloat rowH = eva ? QIEvaRowH : ((narrow ? 26 : 28) - (hasNote ? 2 : 0));
    CGFloat textDY = eva ? 5.0 : 0.0;
    for (NSUInteger i = 0; i < 4; i++) {
        NSArray *pair = i < p.dims.count ? p.dims[i] : @[@"—", @"—"];
        NSString *lb = pair.firstObject ?: @"—";
        BOOL expiryRow = (i == 0 && p.expiry.nearest != nil);
        if (expiryRow) lb = QIExpiryLabelFor(QIExpiryTierFor(p.expiry.nearest));
        if (expiryRow && _hoverExpiryCol == (NSInteger)index) {
            NSRect hr = NSMakeRect(x - 4, dy - 2, w + 8, 20);
            if (eva) {
                [[QIEvaLime() colorWithAlphaComponent:0.12] setFill];
                [QIEvaCutPath(hr, 4) fill];
            } else {
                [[QIBadge() colorWithAlphaComponent:0.55] setFill];
                [[NSBezierPath bezierPathWithRoundedRect:hr xRadius:4 yRadius:4] fill];
            }
        }
        QIDrawText(lb, NSMakeRect(x, dy + textDY, w * 0.44, 16),
                   eva ? [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular]
                       : [NSFont systemFontOfSize:narrow ? 10 : 10.5],
                   eva ? QIEvaTextInk3() : QISmallInk(), NSTextAlignmentLeft);
        NSRect valueR = NSMakeRect(x + w * 0.44, dy + textDY, w * 0.56, 16);
        if (expiryRow) {
            if (eva) {
                NSColor *vc = unavailable ? QIEvaInk3() : [self expiryRowColorForColumn:index];
                // demo 的 .v 没有展开箭头，原生浮层提示的 ▸/▾ 在皮肤下收起。
                NSString *t = [self expiryRowTextForColumn:index];
                t = [[t stringByReplacingOccurrencesOfString:@" ▸" withString:@""]
                            stringByReplacingOccurrencesOfString:@" ▾" withString:@""];
                QIDrawFittedTextMono(t, valueR, 10.5, 9.0, vc, NSTextAlignmentRight);
            } else {
                QIDrawFittedText([self expiryRowTextForColumn:index], valueR,
                                 narrow ? 10.5 : 11, 9.0,
                                 unavailable ? QIInk3() : [self expiryRowColorForColumn:index]);
            }
        } else {
            NSString *val = pair.count > 1 ? pair[1] : @"—";
            if (eva) {
                // demo 的 .v：默认 --ink，.hot 琥珀、.warn 红、.dim --ink2。
                NSColor *vc = unavailable ? QIEvaInk3() : QIEvaDimValueColor(lb, val, accent);
                QIDrawFittedTextMono(val, valueR, 10.5, 9.0, vc, NSTextAlignmentRight);
            } else {
                QIDrawText(val, valueR, [NSFont systemFontOfSize:narrow ? 10.5 : 11],
                           unavailable ? QIInk3() : QIDimValueColor(lb, val, accent),
                           NSTextAlignmentRight);
            }
        }
        if (eva) {
            // .row 的 border-bottom：1px dashed rgba(255,255,255,.055)。
            // AppKit 描边比 Chrome 的 CSS 虚线淡，实测补到 .075 才与 demo
            // 同亮度。用 stroke（source over）而不是 NSRectFill（copy），
            // 否则 0.055 会被写成纯白实线，就是用户指出的「多出来那么多横线」。
            CGFloat dash[2] = {3, 3};
            NSBezierPath *sep = [NSBezierPath bezierPath];
            CGFloat ly = dy + rowH - 0.5;
            [sep moveToPoint:NSMakePoint(x, ly)];
            [sep lineToPoint:NSMakePoint(x + w, ly)];
            [sep setLineDash:dash count:2 phase:0];
            [[NSColor colorWithCalibratedWhite:1 alpha:0.075] setStroke];
            sep.lineWidth = 1;
            [sep stroke];
        }
        dy += rowH;
    }

    if (eva) {
        // demo 的 .u-status：每列底部整行切角描边状态 badge，内容取自真实状态。
        // 注意 Qoder 等来源的失效提示只在 note 里（state 仍为 OK），必须先识别告警词。
        NSString *status = nil, *mark = nil;
        NSColor *tint = accent;
        NSString *note = p.note ?: @"";
        BOOL noteCritical = ([note containsString:@"失效"] || [note containsString:@"登录"] ||
                             [note containsString:@"续期"] || [note containsString:@"缺失"] ||
                             [note containsString:@"过期"]);
        if (unavailable) {
            mark = @"✕"; tint = QIEvaRed();
            status = note.length ? note : @"数据不可用";
        } else if (noteCritical || p.state == QIStateCritical) {
            mark = @"✕"; tint = QIEvaRed();
            status = note.length ? note : @"需要处理";
        } else if (cached) {
            mark = @"△"; tint = QIEvaAmber();
            status = note.length ? note : @"缓存数据";
        } else if (p.state == QIStateWarning || (note.length && p.showNote)) {
            mark = @"△"; tint = QIEvaAmber();
            status = note.length ? note : @"临期监控";
        } else {
            mark = @"∥"; tint = accent;   // demo 的 .badge 用 var(--c) 槽位色
            status = @"服务端直连 · OK";
        }
        NSString *label = [NSString stringWithFormat:@"%@ %@", mark, status];
        NSRect sr = NSMakeRect(x, dy + QIEvaBadgeGap, w, 15);
        if (tint == QIEvaRed()) {
            [[tint colorWithAlphaComponent:0.07] setFill];
            [QIEvaCutPath(sr, 4) fill];
        }
        QIEvaClipBorder(sr, 4, tint);
        // demo 的 .badge：padding 2px 5px、7.5px/1.2，文字比描边下移 2px。
        QIDrawFittedTextAligned(label,
                                NSMakeRect(NSMinX(sr) + 4, NSMinY(sr) + 3,
                                           NSWidth(sr) - 8, 11),
                                7.5, 6.5, tint, NSTextAlignmentLeft);
    } else if (unavailable) {
        QIDrawText(@"未取到本次实时值 · 不显示旧数值", NSMakeRect(x, dy + 1, w, 14),
                   [NSFont systemFontOfSize:narrow ? 9 : 9.5], QIInk3(), NSTextAlignmentLeft);
    } else if (p.note.length && (p.showNote || cached)) {
        QIDrawFittedTextAligned(p.note, NSMakeRect(x, dy + 1, w, 14),
                                narrow ? 9 : 9.5, 8.0, QIOrange(), NSTextAlignmentLeft);
    }
    CGContextSetAlpha(ctx, 1.0);
}

#pragma mark v1.6 Effects: decode / ripple / magnet

// v1.6.1：环会扩到圆钮外，且触点可能落在按钮边缘（命中区比圆钮大 6pt），
// 脏矩形按「圆钮中心 ±42pt」留足余量，避免环被截断。仍只是一次性局部重绘。
- (NSRect)fxButtonDirtyRect { return NSInsetRect([self refreshButtonRect], -42, -42); }

- (BOOL)effectsActive {
    return _fxTimer != nil || _decodeActive || _rippleActive ||
           _magnetActive || _magnetReturning || _popAnimating ||
           fabs(_scrollX - _scrollTarget) > 0.5 || _scrollLastEvent != nil;
}

- (void)ensureFXTimer {
    if (_fxTimer) return;
    _fxTimer = [NSTimer scheduledTimerWithTimeInterval:0.028 target:self
                                              selector:@selector(fxTick:)
                                              userInfo:nil repeats:YES];
}

- (void)fxTick:(NSTimer *)timer {
    BOOL more = NO, full = NO;
    if (_decodeActive) {
        CGFloat p = QIElapsed(_decodeStart) / 0.62;
        if (p >= 1) { _decodeActive = NO; _decodeProgress = 1; full = YES; }
        else { _decodeProgress = p; more = YES; full = YES; }
    }
    if (_rippleActive) {
        CGFloat p = QIElapsed(_rippleStart) / 0.55;
        if (p >= 1) _rippleActive = NO;
        else { _rippleProgress = p; more = YES; }
    }
    if (_magnetReturning) {
        CGFloat p = QIElapsed(_magnetReturnStart) / 0.16;
        if (p >= 1) { _magnetReturning = NO; _magnetOffset = NSZeroPoint; }
        else {
            _magnetOffset = NSMakePoint(_magnetReturnFrom.x * (1 - p),
                                        _magnetReturnFrom.y * (1 - p));
            more = YES;
        }
    }
    if (_popAnimating) {
        CGFloat p = QIElapsed(_popStart) / 0.16;
        if (p >= 1) { _popAnimating = NO; _popAlpha = 1.0; }
        else { _popAlpha = p; more = YES; }
    }
    // v1.6.7：横滑缓动。与三效果共用同一个按需定时器，静止即停表。
    if (!_scrollOverride) {
        // 停止滚动 0.18s 后吸附到最近的一页，避免停在「半张卡片」的尴尬位置。
        // v1.7.0：页数动态计算，不再只有 0 / max 两档。
        if (_scrollLastEvent && QIElapsed(_scrollLastEvent) > 0.18) {
            _scrollTarget = [self offsetForPage:[self nearestPageForOffset:_scrollTarget]];
            _scrollLastEvent = nil;
        }
        CGFloat dist = _scrollTarget - _scrollX;
        if (fabs(dist) > 0.5) {
            CGFloat step = QIReduceMotion() ? dist : dist * 0.30;
            if (fabs(step) < 0.6) step = dist;   // 收敛，不留亚像素残差
            _scrollX += step;
            more = YES; full = YES;
        } else {
            _scrollX = _scrollTarget;
        }
        if (_scrollLastEvent) more = YES;       // 等待吸附判定
    }
    if (full) [self setNeedsDisplay:YES];
    else {
        NSRect dirty = [self fxButtonDirtyRect];
        if (_hoverExpiryCol >= 0 || _popAnimating)
            dirty = NSUnionRect(dirty, [self expiryDirtyRect]);
        [self setNeedsDisplayInRect:dirty];
    }
    if (!more) { [_fxTimer invalidate]; _fxTimer = nil; }
}

/// 刷新完成（仅用户主动触发那一次）时播放，静默定时刷新不打扰。
- (void)playDecodeAnimation {
    if (QIReduceMotion()) return;
    _decodeActive = YES;
    _decodeStart = [NSDate date];
    _decodeProgress = 0;
    [self ensureFXTimer];
    [self setNeedsDisplay:YES];
}

- (void)startRippleAtPoint:(NSPoint)point {
    if (QIReduceMotion()) return;
    _rippleActive = YES;
    _rippleStart = [NSDate date];
    _rippleProgress = 0;
    _rippleAt = point;
    [self ensureFXTimer];
    [self setNeedsDisplayInRect:[self fxButtonDirtyRect]];
}

/// 面板收起时由 QIAppDelegate 调用：停表、清状态，杜绝任何后台动画 / 倒计时。
- (void)stopEffects {
    [_fxTimer invalidate]; _fxTimer = nil;
    [self stopExpiryTicker];
    _decodeActive = NO; _rippleActive = NO;
    _magnetActive = NO; _magnetReturning = NO;
    _magnetOffset = NSZeroPoint;
    _decodeProgress = 1; _rippleProgress = 0;
    _hoverExpiryCol = -1; _popAlpha = 0; _popAnimating = NO; _popStart = nil;
    _closeHover = NO; _closePressed = NO;   // v1.6.5：收起即复位关闭按钮态
    [self resetScroll];                     // v1.6.7：收起后回到第一页，下次展开从常用 4 源开始
    [self setNeedsDisplay:YES];
}

- (void)beginMagnetReturn {
    if (fabs(_magnetOffset.x) < 0.2 && fabs(_magnetOffset.y) < 0.2) {
        _magnetOffset = NSZeroPoint;
        [self setNeedsDisplayInRect:[self fxButtonDirtyRect]];
        return;
    }
    if (QIReduceMotion()) {
        _magnetOffset = NSZeroPoint;
        [self setNeedsDisplayInRect:[self fxButtonDirtyRect]];
        return;
    }
    _magnetReturning = YES;
    _magnetReturnStart = [NSDate date];
    _magnetReturnFrom = _magnetOffset;
    [self ensureFXTimer];
}

/// 磁吸是事件驱动的：只有光标进入按钮附近才偏移，鼠标静止时不占用定时器。
/// v1.6.2：到期行悬浮判定放在减弱动态效果检查之前——减弱动态只关动画，不关明细。
- (void)mouseMoved:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger col = [self columnAtPoint:pt];
    NSInteger hover = -1;
    if (col >= 0 && (NSUInteger)col < self.providers.count &&
        self.providers[col].expiry.nearest &&
        NSPointInRect(pt, NSInsetRect([self expiryRowRectForColumn:(NSUInteger)col], -6, -6)))
        hover = col;
    [self setExpiryHoverColumn:hover];
    // v1.6.5：关闭按钮 hover 是「状态反馈」而非动画，减弱动态效果下同样生效，
    // 所以放在 QIReduceMotion 检查之前，只做局部重绘。
    BOOL onClose = NSPointInRect(pt, NSInsetRect([self closeButtonRect], -6, -6));
    if (_closeHover != onClose) {
        _closeHover = onClose;
        [self setNeedsDisplayInRect:NSInsetRect([self closeButtonRect], -8, -8)];
    }
    if (QIReduceMotion()) return;
    // 关闭按钮区不参与刷新钮磁吸，避免两个按钮互相抢偏移。
    if (onClose) {
        if (_magnetActive) { _magnetActive = NO; [self beginMagnetReturn]; }
        return;
    }
    NSRect rb = [self refreshButtonRect];
    if (NSPointInRect(pt, NSInsetRect(rb, -22, -22))) {
        CGFloat dx = MAX(-5.0, MIN(5.0, (pt.x - NSMidX(rb)) * 0.42));
        CGFloat dy = MAX(-5.0, MIN(5.0, (pt.y - NSMidY(rb)) * 0.42));
        _magnetActive = YES;
        _magnetReturning = NO;
        if (fabs(dx - _magnetOffset.x) > 0.2 || fabs(dy - _magnetOffset.y) > 0.2) {
            _magnetOffset = NSMakePoint(dx, dy);
            [self setNeedsDisplayInRect:[self fxButtonDirtyRect]];
        }
    } else if (_magnetActive) {
        _magnetActive = NO;
        [self beginMagnetReturn];
    }
}

#pragma mark Interaction

- (NSInteger)columnAtPointForProbe:(NSPoint)pt { return [self columnAtPoint:pt]; }

/// 与 drawRect 的维度行完全同一个取色函数，探针可据此断言中性文案不着橙色。
- (NSColor *)dimValueColorForProbeAtColumn:(NSUInteger)index row:(NSUInteger)row {
    if (index >= self.providers.count) return QIInk2();
    QIProvider *p = self.providers[index];
    if (row >= p.dims.count) return QIInk2();
    NSArray<NSString *> *pair = p.dims[row];
    NSString *label = pair.firstObject ?: @"";
    NSString *value = pair.count > 1 ? pair[1] : @"—";
    return QIDimValueColor(label, value, QIAccentForId(p.identifier));
}

- (NSInteger)columnAtPoint:(NSPoint)pt {
    // v1.6.7：只有落在列可视区内的点才命中，避免点标题栏 / 页脚 /
    // 滚出视口的栏时误判（横滑后 columnX 可能为负或超出窗口宽）。
    if (!NSPointInRect(pt, [self columnClipRect])) return -1;
    NSUInteger n = self.providers.count;
    CGFloat colW = [self columnWidth];
    for (NSUInteger i = 0; i < n; i++) {
        CGFloat x = [self columnX:i];
        if (pt.x >= x - QIGap / 2 && pt.x <= x + colW + QIGap / 2) return (NSInteger)i;
    }
    return -1;
}

- (NSInteger)insertIndexAtX:(CGFloat)px {
    NSUInteger n = self.providers.count;
    CGFloat colW = [self columnWidth];
    for (NSUInteger i = 0; i < n; i++) {
        CGFloat mid = [self columnX:i] + colW / 2;
        if (px < mid) return (NSInteger)i;
    }
    return (NSInteger)n;
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    // v1.6.5：关闭按钮优先判定；两个命中区相接不重叠，顺序无歧义。
    if (NSPointInRect(pt, NSInsetRect([self closeButtonRect], -6, -6))) {
        _closePressed = YES;
        [self setNeedsDisplayInRect:NSInsetRect([self closeButtonRect], -8, -8)];
        if ([self.delegate respondsToSelector:@selector(panelDidRequestClose:)])
            [self.delegate panelDidRequestClose:self];
        return;
    }
    if (NSPointInRect(pt, NSInsetRect([self refreshButtonRect], -6, -6))) {
        _refreshPressed = YES;
        [self startRippleAtPoint:pt];   // v1.6：按下即扩散波纹
        [self setNeedsDisplay:YES];
        if ([self.delegate respondsToSelector:@selector(panelDidRequestRefresh:)])
            [self.delegate panelDidRequestRefresh:self];
        return;
    }
    // v1.7.0：点分页箭头翻一页；鼠标用户没有触控板也能看到后面的来源。
    if ([self maxScrollOffset] > 0) {
        NSUInteger cnt = [self pageCount];
        NSUInteger page = [self currentPage];
        if (NSPointInRect(pt, NSInsetRect([self pageLeftRect], -2, -4))) {
            [self scrollToPage:(page > 0 ? page - 1 : 0) animated:YES];
            return;
        }
        if (NSPointInRect(pt, NSInsetRect([self pageRightRect], -2, -4))) {
            [self scrollToPage:MIN(page + 1, cnt - 1) animated:YES];
            return;
        }
        // 圆点区域也响应：按点击位置换算成最近的圆点序号，逐点直达对应页。
        // 与绘制用同一套 firstCx / step，保证「看到哪个点就跳到哪页」；
        // EVA 皮肤圆点间距 7pt，命中区也必须跟着换成整段 51pt。
        BOOL evaHit = [self evaSkinActive];
        NSRect pc = evaHit ? NSInsetRect([self pageControlRect], -4, -4)
                           : NSInsetRect([self pageControlRect], 18, -4);
        if (NSPointInRect(pt, pc)) {
            CGFloat dotStep = evaHit ? 7.0 : 14.0;
            CGFloat firstCx = NSMidX(pc) - (cnt - 1) * dotStep / 2.0;
            NSInteger hit = (NSInteger)round((pt.x - firstCx) / dotStep);
            hit = MAX(0, MIN((NSInteger)cnt - 1, hit));
            [self scrollToPage:(NSUInteger)hit animated:YES];
            return;
        }
    }
    NSInteger idx = [self columnAtPoint:pt];
    if (idx < 0) return;
    _dragStart = pt;
    _dragFrom = idx;
    _dragInsert = -1;
    _dragging = NO;
}

- (void)mouseDragged:(NSEvent *)event {
    if (_dragFrom < 0) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    if (!_dragging && fabs(pt.x - _dragStart.x) < 6) return;
    _dragging = YES;
    _dragInsert = [self insertIndexAtX:pt.x];
    [self setNeedsDisplay:YES];
    if ([self.delegate respondsToSelector:@selector(panelMouseDidEnter:)])
        [self.delegate panelMouseDidEnter:self];   // 拖拽期间不自动收起
}

- (void)mouseUp:(NSEvent *)event {
    if (_closePressed) {
        _closePressed = NO;
        [self setNeedsDisplayInRect:NSInsetRect([self closeButtonRect], -8, -8)];
        return;
    }
    if (_refreshPressed) {
        _refreshPressed = NO;
        [self setNeedsDisplay:YES];
        return;
    }
    BOOL wasDragging = _dragging;
    if (_dragging && _dragInsert >= 0) {
        NSInteger from = _dragFrom;
        NSInteger to = _dragInsert;
        if (to != from && to != from + 1) {
            [[QIStore shared] moveFromIndex:(NSUInteger)from toIndex:(NSUInteger)to];
            [self reload];
            if ([self.delegate respondsToSelector:@selector(panelDidChangeOrder:)])
                [self.delegate panelDidChangeOrder:self];
        }
    }
    // v1.7.7：失效态的卡片整块可点，直接请上层重新登录该来源的网页会话。
    // 只在「按下与抬起在同一列、且从未进入拖拽」时触发，不与拖拽排序抢手势；
    // 关闭 / 刷新 / 分页命中已在 mouseDown 提前 return，不会走到这里。
    NSInteger tapCol = (!wasDragging && _dragFrom >= 0) ? _dragFrom : -1;
    _dragFrom = -1; _dragInsert = -1; _dragging = NO;
    [self handleTapAtColumn:tapCol];
    [self setNeedsDisplay:YES];
    [self.window makeFirstResponder:nil];
}

/// v1.7.8：点击判定单独抽出，真实 mouseUp 与探针共用同一份逻辑。
- (void)handleTapAtColumn:(NSInteger)tapCol {
    if (tapCol < 0 || tapCol >= (NSInteger)self.providers.count) return;
    QIProvider *tapped = self.providers[tapCol];
    // v1.8.0：Qoder 效期通道降级/临期时 state 仍为 OK（SDK 数字实时），
    // 用 offersRelogin 标记「点击可去登录续期」，与失效态共用同一恢复路径。
    if ((tapped.state == QIStateUnavailable || tapped.offersRelogin) &&
        [self.delegate respondsToSelector:@selector(panel:didRequestReloginFor:)])
        [self.delegate panel:self didRequestReloginFor:tapped.identifier];
}

- (void)simulateTapForProbe:(NSInteger)column { [self handleTapAtColumn:column]; }

- (void)rightMouseDown:(NSEvent *)event {
    [self.nextResponder rightMouseDown:event];
}

@end
