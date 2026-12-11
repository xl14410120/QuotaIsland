#import <AppKit/AppKit.h>
#import <stdlib.h>

NS_ASSUME_NONNULL_BEGIN

// ---------------------------------------------------------------------------
// 颜色：来自用户指定截图的逐像素采样（见 PRD 第 6 节）
// ---------------------------------------------------------------------------
NS_INLINE NSColor *QIColor(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [NSColor colorWithSRGBRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:a];
}
NS_INLINE NSColor *QIPanelBG(void)   { return QIColor(0x1B, 0x1B, 0x1D, 1); }
NS_INLINE NSColor *QIInk(void)       { return QIColor(0xF5, 0xF5, 0xF7, 1); }
NS_INLINE NSColor *QIInk2(void)      { return QIColor(0xB4, 0xB2, 0xA9, 1); }
NS_INLINE NSColor *QIInk3(void)      { return QIColor(0x5F, 0x5E, 0x5A, 1); }
/// v1.6.9：毛玻璃底色比纯黑亮一档，次级小字（10px 副标题 / 维度标签 /
/// 页脚状态）用这档提亮灰，保证对比度；图形（拖拽点、轨道）仍用 QIInk3。
/// 与 HTML demo 的 .dim .k / .plan 同色，避免两种介质观感不一致。
NS_INLINE NSColor *QISecondaryInk(void) { return QIColor(0xA2, 0xA0, 0x99, 1); }
NS_INLINE NSColor *QIBlue(void)      { return QIColor(0x37, 0x8A, 0xDD, 1); }
NS_INLINE NSColor *QIOrange(void)    { return QIColor(0xEE, 0xA0, 0x26, 1); }
NS_INLINE NSColor *QIRed(void)       { return QIColor(0xE2, 0x4B, 0x4A, 1); }
NS_INLINE NSColor *QITrack(void)     { return QIColor(0x33, 0x33, 0x33, 1); }
NS_INLINE NSColor *QIHair(void)      { return QIColor(0x2C, 0x2C, 0x2A, 1); }
NS_INLINE NSColor *QIBadge(void)     { return QIColor(0x31, 0x31, 0x2F, 1); }

// ---------------------------------------------------------------------------
// 背景样式四态。设置窗口可实时切换，默认回到用户偏好的经典纯黑。
//  0 经典纯黑 = v1.6.8 及以前的 QIPanelBG() 均匀 #1B1B1D，零额外资源
//  1 深色磨砂 = v1.6.9 首版，中性冷灰雾面 + 静态噪点（观感仍接近黑）
//  2 毛玻璃   = v1.6.9d，demo 玻璃层离屏烘出的 1x/2x 位图
//  3 EVA 主题 = v1.8.13，NERV 终端风：近黑底 + 青色网格 + CRT 扫描线 +
//               荧光绿角标 / 顶部高光线。纯背景层，内容绘制不变。
// 优先级：环境变量 QI_THEME（自检用）> QI.theme.v1 > 旧 QI_GLASS / QI.glass.v1。
// 旧开关保留兼容，避免历史用户配置失效；新 key 一旦写入就完全接管。
// ---------------------------------------------------------------------------
typedef NS_ENUM(NSInteger, QIBackgroundStyle) {
    QIBackgroundStyleClassicBlack = 0,
    QIBackgroundStyleDarkFrost    = 1,
    QIBackgroundStyleGlass        = 2,
    QIBackgroundStyleEVA          = 3,
};

/// 纯函数：只依赖传入的四个值，便于自检验证默认值与优先级而不碰偏好设置。
NS_INLINE QIBackgroundStyle QIResolveBackgroundStyle(NSString * _Nullable env,
                                                     id _Nullable theme,
                                                     NSString * _Nullable legacyEnv,
                                                     id _Nullable legacy) {
    if (env.length) {
        if ([env isEqualToString:@"1"] ||
            [env caseInsensitiveCompare:@"dark"] == NSOrderedSame)
            return QIBackgroundStyleDarkFrost;
        if ([env isEqualToString:@"2"] ||
            [env caseInsensitiveCompare:@"glass"] == NSOrderedSame)
            return QIBackgroundStyleGlass;
        if ([env isEqualToString:@"3"] ||
            [env caseInsensitiveCompare:@"eva"] == NSOrderedSame)
            return QIBackgroundStyleEVA;
        return QIBackgroundStyleClassicBlack;
    }
    if (theme) {
        NSInteger v = [theme integerValue];
        if (v == 1) return QIBackgroundStyleDarkFrost;
        if (v == 2) return QIBackgroundStyleGlass;
        if (v == 3) return QIBackgroundStyleEVA;
        return QIBackgroundStyleClassicBlack;
    }
    if ([legacyEnv isEqualToString:@"1"]) return QIBackgroundStyleGlass;
    if ([legacyEnv isEqualToString:@"0"]) return QIBackgroundStyleClassicBlack;
    if (legacy) return [legacy boolValue] ? QIBackgroundStyleGlass
                                          : QIBackgroundStyleClassicBlack;
    return QIBackgroundStyleClassicBlack;   // 默认：经典纯黑
}

NS_INLINE QIBackgroundStyle QICurrentBackgroundStyle(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return QIResolveBackgroundStyle(
        NSProcessInfo.processInfo.environment[@"QI_THEME"],
        [d objectForKey:@"QI.theme.v1"],
        NSProcessInfo.processInfo.environment[@"QI_GLASS"],
        [d objectForKey:@"QI.glass.v1"]);
}

NS_INLINE void QISetBackgroundStyle(QIBackgroundStyle style) {
    [NSUserDefaults.standardUserDefaults setInteger:style forKey:@"QI.theme.v1"];
}

// 来源识别色：让各列在视觉上可区分，不再是「一片蓝白」。
// 状态色（橙 / 红）在真正告急或缓存态时覆盖识别色，语义优先于装饰。
NS_INLINE NSColor *QIViolet(void)    { return QIColor(0xA5, 0x8B, 0xF2, 1); }  // Cursor
NS_INLINE NSColor *QITeal(void)      { return QIColor(0x3E, 0xC1, 0x9B, 1); }  // WorkBuddy AI 国际
NS_INLINE NSColor *QIRose(void)      { return QIColor(0xE8, 0x7A, 0x9A, 1); }  // 快照/降级提示
NS_INLINE NSColor *QIMint(void)      { return QIColor(0x7E, 0xD9, 0x7A, 1); }  // v1.6.7：TRAE CN
NS_INLINE NSColor *QIAqua(void)      { return QIColor(0x5F, 0xC8, 0xD8, 1); }  // v1.7.0：QuWork
NS_INLINE NSColor *QIAmber(void)     { return QIColor(0xE0, 0xB4, 0x4E, 1); }  // v1.8.1：MiniMax
NS_INLINE NSColor *QICoral(void)     { return QIColor(0xE0, 0x7C, 0x6E, 1); }  // v1.8.4：MonkeyCode
NS_INLINE NSColor *QISky(void)       { return QIColor(0x5B, 0xA8, 0xE8, 1); }  // v1.8.5：Qoder 国际版
NS_INLINE NSColor *QIOrchid(void)    { return QIColor(0xD1, 0x8B, 0xE8, 1); }  // v1.9.0：TeleAgent

NS_INLINE NSColor *QIAccentForId(NSString *identifier) {
    if ([identifier isEqualToString:@"cursor"])   return QIViolet();
    if ([identifier isEqualToString:@"workbuddy"])return QIBlue();
    if ([identifier isEqualToString:@"wb-intl"])  return QITeal();
    if ([identifier isEqualToString:@"qoder"])    return QIOrange();
    if ([identifier isEqualToString:@"trae"])     return QIMint();
    if ([identifier isEqualToString:@"quwork"])   return QIAqua();
    if ([identifier isEqualToString:@"minimax"])  return QIAmber();
    if ([identifier isEqualToString:@"monkeycode"]) return QICoral();
    if ([identifier isEqualToString:@"qoder-intl"]) return QISky();
    if ([identifier isEqualToString:@"teleagent"]) return QIOrchid();
    return QIInk2();
}

// ---------------------------------------------------------------------------
// v1.7.2：JSON 安全取值。NSJSONSerialization 把 JSON null 变成 NSNull，
// 而 NSNull 不响应 doubleValue / boolValue / integerValue / objectForKeyedSubscript:；
// `x ?: @0` 也拦不住它（NSNull 非 nil）。服务端把可选字段写成 null、字段改名或
// 返回 WAF 文本时，旧的直接取值会在刷新队列上抛 NSInvalidArgumentException，
// 整轮刷新中断且没有文案。统一走下面几个纯函数：类型不符返回安全默认值，
// 且 QIHasNumber 可明确区分「字段缺失」与「真实 0」，绝不把缺失当 0 通过校验。
// ---------------------------------------------------------------------------
NS_INLINE NSDictionary *_Nullable QIDict(id v) {
    return [v isKindOfClass:NSDictionary.class] ? (NSDictionary *)v : nil;
}
NS_INLINE NSArray *_Nullable QIArray(id v) {
    return [v isKindOfClass:NSArray.class] ? (NSArray *)v : nil;
}
NS_INLINE NSString *_Nullable QIStr(id v) {
    return [v isKindOfClass:NSString.class] ? (NSString *)v : nil;
}
/// 只接受 NSNumber，或能被 strtod 完整解析的数字字符串（服务端积分常给字符串）。
/// NSNull / 任意其他对象 / 非数字字符串一律返回 nil。
NS_INLINE NSNumber *_Nullable QINumber(id v) {
    if ([v isKindOfClass:NSNumber.class]) return (NSNumber *)v;
    if (![v isKindOfClass:NSString.class]) return nil;
    NSString *s = [(NSString *)v stringByTrimmingCharactersInSet:
                   NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length) return nil;
    const char *c = s.UTF8String;
    if (!c) return nil;
    char *end = NULL;
    double d = strtod(c, &end);
    if (end == c || *end != '\0') return nil;
    return @(d);
}
NS_INLINE BOOL QIHasNumber(id v) { return QINumber(v) != nil; }
NS_INLINE double QIDouble(id v)   { return QINumber(v).doubleValue; }
NS_INLINE NSInteger QIInteger(id v) { return QINumber(v).integerValue; }
NS_INLINE long long QILongLong(id v) { return QINumber(v).longLongValue; }
NS_INLINE BOOL QIBoolValue(id v) { return QINumber(v).boolValue; }

/// v1.7.2：节流用墙钟 NSDate，NTP 校正 / 手动改时间 / 睡眠后时钟回拨会让
/// timeIntervalSinceDate 变负，`>= gap` 恒假，该来源将永远不再取数（只有强制刷新能打破）。
/// 这里把「距上次尝试为负」也判为已过期，立即重取并把时间戳拉回当前。
NS_INLINE BOOL QIThrottleElapsed(NSDate * _Nullable last, NSTimeInterval gap) {
    if (!last) return YES;
    NSTimeInterval d = [[NSDate date] timeIntervalSinceDate:last];
    return d < 0 || d >= gap;
}

// ---------------------------------------------------------------------------
// 布局常量
// v1.2：用户反馈「看板整体太长了，改成 4 个软件是你当前 3 个的长度」，
//       因此 ≥3 来源时锁定同一总宽，列宽按 n 反算；该约束 v1.5.4 仍保留。
// v1.5.4：用户反馈「4 个软件还是太宽」「上下留白太多」「单位字太小」，
//       参考其展开图（深色面板宽 ≈ 2.3 × 高）重新配比：
//       总宽 1046 → 840（4 源列宽 227 → 187），高度 430 → 360，
//       标题栏 70 → 56、页脚 34 → 28，省下的空间还给主数值与单位字号。
//       窄列不再靠一味缩小字号适配，而是按剩余宽度自适应、下限 21pt。
// ---------------------------------------------------------------------------
static CGFloat const QIPad          = 22.0;
static CGFloat const QIGap          = 16.0;
static CGFloat const QIColBase      = 260.0;
static CGFloat const QIMaxWidth     = 840.0;
static CGFloat const QIPanelHeight  = 342.0;  // v1.6.9b：与标题栏同步压缩，消除上方留白
static CGFloat const QITitleHeight  = 44.0;   // v1.6.9b：56 -> 44，去掉状态行后标题栏不再需要那么高
static CGFloat const QIFooterHeight = 28.0;
static CGFloat const QIStatusWidth  = 18.0;
static CGFloat const QIRefreshDefault = 300.0;  // 5 分钟
static CGFloat const QIQoderInterval  = 900.0;  // 成功时 15 分钟，与普通刷新解耦
// 逐包效期通道失败时（多为官网会话 Cookie 滑动过期间隙）缩短节流，
// 让下一次常规刷新（5 分钟）就能重试，而不是被锁死 15 分钟。
static CGFloat const QIQoderFailRetry = 60.0;
static CGFloat const QINarrowColumn   = 250.0;  // 列宽小于此值启用紧凑排版

/// Qoder 本轮节流间隔：逐包效期通道失败时缩短，成功后恢复 15 分钟。
/// 抽成公共内联函数，便于 QI_PROBE=qoderfail 直接断言，不依赖运行时状态。
NS_INLINE NSTimeInterval QIQoderGap(BOOL webFailed) {
    return webFailed ? (NSTimeInterval)QIQoderFailRetry : (NSTimeInterval)QIQoderInterval;
}

NS_INLINE CGFloat QIColForCount(NSUInteger n) {
    if (n == 0) n = 1;
    if (n <= 2) return QIColBase;
    return floor((QIMaxWidth - 2 * QIPad - (n - 1) * QIGap) / n);
}
NS_INLINE CGFloat QIWidthForCount(NSUInteger n) {
    if (n == 0) n = 1;
    if (n <= 2) return 2 * QIPad + n * QIColBase + (n - 1) * QIGap;
    return QIMaxWidth;   // 3 源及以上精确锁定同一总宽
}

// ---------------------------------------------------------------------------
// v1.6.7 横滑：窗口宽度恒定 840（QIWidthForCount 在 n>=3 时已锁定），
// 但列数超过 4 时不再继续压窄列宽，而是把内容做成可横向滚动的"胶片"，
// 视口一次显示 QIVisibleColumns 栏，左右横滑露出后面的来源。
// 列宽按 4 栏反算 = 187pt；每多一栏内容增加 203pt（一栏 187 + 间距 16）：
//   5 栏总宽 1043 / 可滑 203（2 页）、6 栏总宽 1246 / 可滑 406（3 页）。
// v1.7.0：第 6 源 QuWork 加入，翻页改为按栏步进、页数动态计算。
// ---------------------------------------------------------------------------
static NSUInteger const QIVisibleColumns = 4;
NS_INLINE CGFloat QIColForViewport(NSUInteger n) {
    // 少于等于 4 栏沿用旧布局（1/2 栏宽、3/4 栏反算）；多于 4 栏锁定 4 栏列宽。
    if (n <= QIVisibleColumns) return QIColForCount(n);
    return QIColForCount(QIVisibleColumns);
}
NS_INLINE CGFloat QIContentWidthForCount(NSUInteger n) {
    if (n == 0) return 0;
    return 2 * QIPad + n * QIColForViewport(n) + (n - 1) * QIGap;
}
NS_INLINE CGFloat QIScrollRangeForCount(NSUInteger n, CGFloat viewportWidth) {
    CGFloat content = QIContentWidthForCount(n);
    return content > viewportWidth ? content - viewportWidth : 0;
}

// ---------------------------------------------------------------------------
// 状态与数据模型
// ---------------------------------------------------------------------------
typedef NS_ENUM(NSUInteger, QIState) {
    QIStateOK = 0,
    QIStateWarning,
    QIStateCritical,
    QIStateUnavailable,   // 数据不可用
    QIStatePending,       // 等待下次同步
    QIStateCached,        // v1.5 起不再产生：保留枚举兼容旧快照文件与绘制分支
};

// v1.6.2 方案 G：到期信息只存「接口原始事实」，档位与文案在绘制时按当前时间算，
// 避免跨过午夜后仍显示「今天」。仅 WorkBuddy 两个来源有逐笔周期，其余来源为 nil。
typedef NS_ENUM(NSUInteger, QIExpiryTier) {
    QIExpiryTierNone = 0,
    QIExpiryTierToday,
    QIExpiryTierTomorrow,
    QIExpiryTierLater,
};

@interface QIExpiryEntry : NSObject
@property (nonatomic, strong) NSDate *date;      // CycleEndTime，精确到秒
@property (nonatomic, copy) NSString *timeText;  // HH:mm
@property (nonatomic, copy) NSString *reason;    // 归一化短来源：签到 / 成长计划 / QQ 渠道 …
@property (nonatomic, assign) double remain;     // CycleCapacityRemainPrecise
@property (nonatomic, assign) double capacity;   // CycleCapacitySizePrecise
@end

@interface QIExpiryInfo : NSObject
@property (nonatomic, strong, nullable) NSDate *nearest;               // 未来最近一笔
@property (nonatomic, copy) NSArray<QIExpiryEntry *> *entries;         // 与 nearest 同日的笔（最多 2）
@property (nonatomic, assign) NSUInteger extraCount;                   // 同日未展开的其余笔数
@property (nonatomic, assign) double loss;                             // 同日各笔剩余之和 = 失效量
@property (nonatomic, assign) double rollout30;                        // 30 天内到期且仍有剩余的合计
@property (nonatomic, strong, nullable) NSDate *rolloutStart;          // 其中最早一笔的到期时刻
@property (nonatomic, assign) double totalCredits;                     // 交叉校验用
@property (nonatomic, copy, nullable) NSString *rolloutTitle;          // v1.6.3：默认「起滚出」，Qoder 用「起失效」
@property (nonatomic, assign) NSUInteger totalPackages;                // v1.6.3：活跃包总数，浮层附注
@end

@interface QIProvider : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *badge;
@property (nonatomic, copy) NSString *plan;
@property (nonatomic, copy, nullable) NSString *value;  // 主数值，降级时为 nil
@property (nonatomic, copy) NSString *unit;
@property (nonatomic, copy) NSString *caption;    // 说明行
@property (nonatomic, copy) NSArray<NSArray<NSString *> *> *dims;  // 4 行 [label, value]
@property (nonatomic, assign) CGFloat remainPercent;  // 0...100，剩余比例
@property (nonatomic, assign) QIState state;
@property (nonatomic, copy) NSString *note;       // 降级备注
@property (nonatomic, assign) BOOL showNote;      // v1.6.6：state=OK 时也显示 note 行（效期通道降级/临期预警）
@property (nonatomic, assign) BOOL offersRelogin; // v1.8.0：点击卡片可触发浏览器登录恢复（不限失效态）
@property (nonatomic, copy) NSString *detail;     // 页脚/设置里的取数说明
@property (nonatomic, strong, nullable) QIExpiryInfo *expiry;  // v1.6.2：逐笔到期，仅 WB 来源
+ (instancetype)withId:(NSString *)identifier name:(NSString *)name;
@end

// 全局顺序（与 demo 的 state.order 等价），持久化到 NSUserDefaults
/// v1.6.6：Qoder 官网会话失效后的一次性短重试完成，通知看板重绘。
/// 非常驻定时器，只在失败窗口内按需触发，成功即止。
static NSString *const QIStoreDidRefreshNotification = @"QIStoreDidRefreshNotification";

static NSString *const QIOrderKey = @"QI.order.v1";
static NSString *const QIEnabledKey = @"QI.enabled.v1";
static NSString *const QIIntervalKey = @"QI.interval.v1";
static NSString *const QILockedKey = @"QI.locked.v1";
// v1.4 的 QI.wakeOnRefresh.v1 / QI.wakeOnTimer.v1 已废弃：v1.5 不再启动任何客户端。

// v1.4 引入、v1.5 沿用：一次「获取最新值」刷新的结果报告，供面板给出明确反馈。
@interface QIRefreshReport : NSObject
@property (nonatomic, assign) NSUInteger liveCount;
@property (nonatomic, assign) NSUInteger cachedCount;   // v1.5 恒为 0
@property (nonatomic, assign) NSUInteger downCount;
@property (nonatomic, assign) NSUInteger reusedCount;   // v1.5 恒为 0：不再沿用上次值
@property (nonatomic, assign) BOOL allLive;
@property (nonatomic, assign) BOOL didWake;             // v1.5 恒为 NO：不再拉起客户端
@property (nonatomic, copy) NSString *wokeName;
@property (nonatomic, assign) NSTimeInterval elapsed;
@property (nonatomic, copy) NSString *headline;  // 标题栏：「16:42 · 4 项服务端实时」
@property (nonatomic, copy) NSString *detail;    // 页脚：逐项结果与下一步动作
@end

// ---------------------------------------------------------------------------
// v1.8.12+：本机私有配置。签名盐 / Qoder 脚本路径等不宜入库的值都放这里。
// 文件：~/Library/Application Support/QuotaIsland/private-config.json（0600）。
// 开源仓库只附 private-config.example.json 占位，真实值由使用者本地填写。
// ---------------------------------------------------------------------------
NS_INLINE NSString * _Nullable QIPrivateConfig(NSString *key) {
    NSString *path = [[NSHomeDirectory() stringByAppendingPathComponent:
                       @"Library/Application Support/QuotaIsland"]
                      stringByAppendingPathComponent:@"private-config.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    NSDictionary *cfg = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![cfg isKindOfClass:NSDictionary.class]) return nil;
    id v = cfg[key];
    return [v isKindOfClass:NSString.class] ? v : nil;
}

NS_ASSUME_NONNULL_END
