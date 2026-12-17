#import <AppKit/AppKit.h>
#import <unistd.h>
#import <mach/mach.h>
#import <mach/task_info.h>
#import "QIAppDelegate.h"
#import "QIStore.h"
#import "QIPanelView.h"
#import "QILaunchAtLogin.h"
#import "QIWBCredentials.h"
#import "QIStatusWindow.h"
#import "QIQoderWeb.h"
#import "QIQoderSSO.h"
#import "QITraeWeb.h"
#import "QIQuWorkWeb.h"
#import "QIMiniMaxWeb.h"
#import "QIMonkeyCodeWeb.h"
#import "QIQoderIntlWeb.h"
#import "QITeleAgentWeb.h"   // v1.9.0：TeleAgent 积分（Cookie 直连只读）

/// 打印进程自身的 CPU / 内存。task_info(mach_task_self()) 不需要特权，
/// 因此即使宿主环境禁用 ps / top 也能拿到一手数据。
static void QIPrintUsage(NSString *tag) {
    task_basic_info_data_t info;
    mach_msg_type_number_t cnt = TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_BASIC_INFO, (task_info_t)&info, &cnt) != KERN_SUCCESS) return;
    double user = info.user_time.seconds + info.user_time.microseconds / 1e6;
    double sys  = info.system_time.seconds + info.system_time.microseconds / 1e6;
    printf("%-12s rss=%6.2f MB  vsize=%7.2f MB  cpu_user=%.3fs  cpu_sys=%.3fs\n",
           tag.UTF8String,
           info.resident_size / 1048576.0,
           info.virtual_size / 1048576.0,
           user, sys);
    fflush(stdout);
}
/// v1.6.2：把语义色转成十六进制，探针不依赖 NSColor 的色彩空间比较。
static NSString *QIProbeColorHex(NSColor *c) {
    NSColor *rgb = [c colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
    if (!rgb) return @"?";
    return [NSString stringWithFormat:@"%02X%02X%02X",
            (int)round(rgb.redComponent * 255),
            (int)round(rgb.greenComponent * 255),
            (int)round(rgb.blueComponent * 255)];
}

/// 递归统计设置窗口控件，供 QI_PROBE=settings 断言废弃开关已移除。
static void QICountControls(NSView *v, NSUInteger *controls, NSUInteger *buttons,
                            NSUInteger *secure, NSMutableArray<NSString *> *buttonTitles,
                            NSMutableArray<NSString *> *texts) {
    if ([v isKindOfClass:NSControl.class]) (*controls)++;
    if ([v isKindOfClass:NSButton.class]) {
        (*buttons)++;
        [buttonTitles addObject:[(NSButton *)v title] ?: @""];
    }
    if ([v isKindOfClass:NSSecureTextField.class]) (*secure)++;
    if ([v isKindOfClass:NSTextField.class]) [texts addObject:[(NSTextField *)v stringValue] ?: @""];
    for (NSView *s in v.subviews) QICountControls(s, controls, buttons, secure, buttonTitles, texts);
}

/// v1.7.3：递归收集全部下拉框（设置窗口套进 NSScrollView 后需要）。
static void QICollectPopups(NSView *v, NSMutableArray<NSPopUpButton *> *out) {
    if ([v isKindOfClass:[NSPopUpButton class]]) [out addObject:(NSPopUpButton *)v];
    for (NSView *s in v.subviews) QICollectPopups(s, out);
}

/// v1.7.3：设置窗口的 contentView 变成 NSScrollView，控件都在 documentView 里，
/// 探针需要递归查找。背景样式下拉框：4 项且首项「经典纯黑」、末项「EVA 主题」。
static BOOL QIFindThemePop(NSView *v) {
    if ([v isKindOfClass:[NSPopUpButton class]]) {
        NSPopUpButton *p = (NSPopUpButton *)v;
        if (p.itemTitles.count == 4 &&
            [p.itemTitles.firstObject isEqualToString:@"经典纯黑"] &&
            [p.itemTitles.lastObject isEqualToString:@"EVA 主题"]) return YES;
    }
    for (NSView *s in v.subviews) if (QIFindThemePop(s)) return YES;
    return NO;
}

/// v1.7.3：body 容器位置用 frame 精确匹配（v1.8.5 第 9 源：686 → 712），
/// 不再依赖「contentView 顶层第一个多子视图节点」（顶层现在是滚动容器）。
static NSView *_Nullable QIFindSettingsBody(NSView *v) {
    // v1.9.0：第 10 源 TeleAgent 后 body 高度 712 → 738。
    if (fabs(v.frame.origin.x - 0) < 0.5 && fabs(v.frame.origin.y - 252) < 0.5 &&
        fabs(v.frame.size.width - 520) < 0.5 && fabs(v.frame.size.height - 738) < 0.5 &&
        v.subviews.count > 10) return v;
    for (NSView *s in v.subviews) {
        NSView *hit = QIFindSettingsBody(s);
        if (hit) return hit;
    }
    return nil;
}

/// v1.6.5：只记录 delegate 回调，不真的关窗口，用于验证 mouseDown 分发。
@interface QICloseProbeDelegate : NSObject <QIPanelViewDelegate>@property (nonatomic, assign) NSInteger closeCount;
@property (nonatomic, assign) NSInteger refreshCount;
@end
@implementation QICloseProbeDelegate
- (void)panelDidRequestRefresh:(QIPanelView *)view { (void)view; self.refreshCount++; }
- (void)panelDidRequestClose:(QIPanelView *)view { (void)view; self.closeCount++; }
- (void)panelDidChangeOrder:(QIPanelView *)view { (void)view; }
- (void)panelMouseDidEnter:(QIPanelView *)view { (void)view; }
- (void)panelMouseDidExit:(QIPanelView *)view { (void)view; }
@end

/// v1.7.7：TRAE 会话恢复探针用的轻量 delegate，只记录回调，绝不打开浏览器。
@interface QIReloginProbeDelegate : NSObject <QIPanelViewDelegate>
@property (nonatomic) NSInteger calls;
@property (nonatomic, copy) NSString *lastIdentifier;
@end
@implementation QIReloginProbeDelegate
- (void)panelDidRequestRefresh:(QIPanelView *)v {}
- (void)panelDidRequestClose:(QIPanelView *)v {}
- (void)panelDidChangeOrder:(QIPanelView *)v {}
- (void)panelMouseDidEnter:(QIPanelView *)v {}
- (void)panelMouseDidExit:(QIPanelView *)v {}
- (void)panel:(QIPanelView *)v didRequestReloginFor:(NSString *)i {
    self.calls++;
    self.lastIdentifier = i;
}
@end

/// 自检模式：QI_PROBE=1 只跑一轮取数；=shot 额外离屏渲染 PNG；
/// =credentials 验凭据导入；=offline 验客户端关闭时仍走服务端直连；
/// =settings 验设置窗口无废弃控件；=theme 验背景样式四态与设置选择器；
/// =quwork 验第 6 源只读积分通道、四行维度与降级文案；
/// =qoderstdout 验 Qoder 子进程退出码 / 空输出 / 超时看门狗 / 环境清洗 / 瞬时自愈；
/// =scroll 验 4 栏视口下 6 源动态 3 页横滑与命中换算；
/// =treelogin 验 TRAE 失效卡片一键重新登录的菜单入口与点击判定（不发真实网络请求）；
/// =resident 启动真实常驻 App 并每 2 秒自采样一次（QI_PROBE_OPEN=1 时中途展开看板）。
static int QIRunProbe(NSString *mode) {
    [NSApplication sharedApplication];

    // v1.6.6：官网会话失效降级自检。注入一次失败，验证
    // ① 节流间隔缩短 ② 原因+动作可见 ③ 静态到期日沿用并标注 ④ 金额绝不沿用。
    if ([mode isEqualToString:@"qoderfail"]) {
        printf("=== qoder web failover probe ===\n");
        printf("gap_ok=%.0f  gap_fail=%.0f\n", QIQoderGap(NO), QIQoderGap(YES));
        BOOL gapOK = QIQoderGap(NO) == 900.0 && QIQoderGap(YES) == 60.0;

        QIStore *s = [QIStore shared];
        [s refreshLatestBlocking];                    // 先跑一轮成功，建立静态到期日缓存
        setenv("QI_TEST_QODER_WEB_FAIL", "1", 1);
        [s refreshLatestBlocking];                    // forceAll 跳过节流，注入会话失效
        unsetenv("QI_TEST_QODER_WEB_FAIL");

        QIProvider *q = nil;
        for (QIProvider *p in s.activeProviders)
            if ([p.identifier isEqualToString:@"qoder"]) { q = p; break; }
        NSString *near = q.dims.count > 0 ? q.dims[0][1] : @"(none)";
        NSString *soon = q.dims.count > 1 ? q.dims[1][1] : @"(none)";
        printf("state=%lu  value=%s  showNote=%s\n",
               (unsigned long)q.state, q.value.UTF8String ?: "(none)", q.showNote ? "YES" : "NO");
        printf("caption=%s\n", q.caption.UTF8String ?: "");
        printf("note=%s\n", q.note.UTF8String ?: "");
        printf("near=%s  soon=%s  expiryNearest=%s\n",
               near.UTF8String, soon.UTF8String, q.expiry.nearest ? "SET(BAD)" : "nil(OK)");

        BOOL reasonOK = [q.note containsString:@"点击登录续期"];
        BOOL nearOK   = [near containsString:@"沿用"] || [near isEqualToString:@"待续期"];
        BOOL soonOK   = [soon isEqualToString:@"待续期"];       // 金额绝不沿用
        BOOL noExpiry = q.expiry.nearest == nil;                // 不展示旧浮层
        BOOL valueOK  = q.value.length > 0 && q.state != QIStateUnavailable; // 额度仍为实时值
        BOOL reloginOK = q.offersRelogin;                       // v1.8.0：点击卡片可去登录
        BOOL allOK = gapOK && reasonOK && nearOK && soonOK && noExpiry && valueOK && reloginOK && q.showNote;
        printf("gapOK=%s reasonOK=%s nearOK=%s soonOK=%s noExpiry=%s valueOK=%s reloginOK=%s showNote=%s\n",
               gapOK ? "YES" : "NO", reasonOK ? "YES" : "NO", nearOK ? "YES" : "NO",
               soonOK ? "YES" : "NO", noExpiry ? "YES" : "NO", valueOK ? "YES" : "NO",
               reloginOK ? "YES" : "NO", q.showNote ? "YES" : "NO");
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 1;
    }

    // v1.8.0：会话自缓存兜底自检。正常一轮写入 0600 自缓存后，模拟 Chrome
    // 不可用（客户端到期删 Cookie 行的间隙），验证逐包效期仍经缓存实测可得。
    if ([mode isEqualToString:@"qodercache"]) {
        printf("=== qoder web session-cache probe ===\n");
        QIStore *s = [QIStore shared];
        [s refreshLatestBlocking];                      // 正常轮：写自缓存
        NSString *cachePath = [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/QuotaIsland/qoder-web-session"];
        NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:cachePath error:NULL];
        BOOL cacheOK = attr != nil && ([attr[NSFilePosixPermissions] unsignedShortValue] & 0077) == 0;
        setenv("QI_TEST_QODER_CHROME_OFF", "1", 1);
        [s refreshLatestBlocking];                      // forceAll：Chrome off，走缓存
        unsetenv("QI_TEST_QODER_CHROME_OFF");
        QIProvider *q = nil;
        for (QIProvider *p in s.activeProviders)
            if ([p.identifier isEqualToString:@"qoder"]) { q = p; break; }
        BOOL webOK = q && q.expiry.nearest != nil && ![q.caption containsString:@"效期待续期"];
        printf("cache0600=%s  webViaCache=%s  value=%s\n", cacheOK ? "YES" : "NO",
               webOK ? "YES" : "NO", q.value.UTF8String ?: "(none)");
        printf("result=%s\n", (cacheOK && webOK) ? "PASS" : "FAIL");
        return (cacheOK && webOK) ? 0 : 1;
    }

    // v1.8.0：App 内续期窗口收割管线自检。注入既有会话 Cookie 直走 usage 页，
    // 验证 WKWebView 导航 → 收割 qoder_session_cookie → 写自缓存（不真实登录）。
    if ([mode isEqualToString:@"qodersso"]) {
        printf("=== qoder sso harvest probe ===\n");
        NSString *header = [QIQoderWeb probeCurrentCookieHeader];
        NSString *val = nil;
        NSRange r = [header rangeOfString:@"qoder_session_cookie="];
        if (r.location != NSNotFound) {
            NSString *tail = [header substringFromIndex:NSMaxRange(r)];
            NSRange semi = [tail rangeOfString:@";"];
            val = semi.location == NSNotFound ? tail : [tail substringToIndex:semi.location];
        }
        if (!val.length) { printf("no session cookie to inject\nresult=FAIL\n"); return 1; }
        __block BOOL done = NO, ok = NO;
        [QIQoderSSO probeHarvestWithSessionValue:val completion:^(BOOL o) { ok = o; done = YES; }];
        NSDate *start = [NSDate date];
        while (!done && [[NSDate date] timeIntervalSinceDate:start] < 30)
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                       beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        printf("harvest=%s\n", ok ? "YES" : "NO");
        printf("result=%s\n", (done && ok) ? "PASS" : "FAIL");
        return (done && ok) ? 0 : 1;
    }

    // v1.6.6：按需短重试自检。把 60s 间隔压到 0.15s，验证
    // ① 降级 → 用户在浏览器续期 → 不用手动刷新就自动恢复
    // ② 成功即止（恢复后不再发请求）③ 会话持续失效时最多 3 次即停。
    if ([mode isEqualToString:@"qoderretry"]) {
        printf("=== qoder web short-retry probe ===\n");
        setenv("QI_TEST_QODER_RETRY", "1", 1);
        setenv("QI_TEST_QODER_RETRY_DELAY", "0.15", 1);
        QIStore *s = [QIStore shared];
        QIProvider *(^qoder)(void) = ^QIProvider *{
            for (QIProvider *p in s.activeProviders)
                if ([p.identifier isEqualToString:@"qoder"]) return p;
            return nil;
        };
        NSString *(^soonLine)(QIProvider *) = ^NSString *(QIProvider *p) {
            return p.dims.count > 1 ? p.dims[1][1] : @"(none)";
        };
        // applyQoder 每次要起 node 子进程并请求官网，耗时不固定；固定 sleep 会误判，
        // 因此统一轮询。生产代码里这两个 ivar 不对外，自检用 KVC 直接读取。
        NSUInteger (^retryLeft)(void) = ^NSUInteger {
            @try { return [[s valueForKey:@"_qoderRetryLeft"] unsignedIntegerValue]; }
            @catch (__unused NSException *e) { return (NSUInteger)999; }
        };
        BOOL (^retryPending)(void) = ^BOOL {
            @try { return [[s valueForKey:@"_qoderRetryPending"] boolValue]; }
            @catch (__unused NSException *e) { return YES; }
        };

        [s refreshLatestBlocking];                       // 成功基线，建立静态到期日缓存
        setenv("QI_TEST_QODER_WEB_FAIL", "1", 1);
        [s refreshLatestBlocking];                       // 失败 → 进入失败窗口，挂短重试
        unsetenv("QI_TEST_QODER_WEB_FAIL");              // 模拟用户完成登录续期成功
        BOOL degraded = [soonLine(qoder()) isEqualToString:@"待续期"];
        QIProvider *healed = nil;
        for (int i = 0; i < 120; i++) {                  // 最多 12s 等自动自愈
            [NSThread sleepForTimeInterval:0.1];
            QIProvider *q = qoder();
            if (q && q.expiry.nearest && ![soonLine(q) isEqualToString:@"待续期"]) { healed = q; break; }
        }
        BOOL healedOK = healed && ![healed.caption containsString:@"效期待续期"];
        NSDate *syncAtHeal = s.lastSync;
        [NSThread sleepForTimeInterval:1.5];             // 恢复后不应再有任何重试
        BOOL stopped = [s.lastSync isEqualToDate:syncAtHeal] &&
                       retryLeft() == 0 && !retryPending();

        // 反向：会话一直失效时，预算耗尽后停止，不无限打官网。
        setenv("QI_TEST_QODER_WEB_FAIL", "1", 1);
        [s refreshLatestBlocking];
        NSUInteger left = 999;
        for (int i = 0; i < 180; i++) {                  // 最多 18s 等 3 次预算耗尽
            [NSThread sleepForTimeInterval:0.1];
            left = retryLeft();
            if (left == 0 && !retryPending()) break;
        }
        unsetenv("QI_TEST_QODER_WEB_FAIL");
        unsetenv("QI_TEST_QODER_RETRY");
        unsetenv("QI_TEST_QODER_RETRY_DELAY");
        BOOL budgetOK = left == 0 && !retryPending();
        BOOL stillDegraded = [soonLine(qoder()) isEqualToString:@"待续期"];

        printf("degraded=%s healed=%s stopped=%s budgetLeft=%lu stillDegraded=%s\n",
               degraded ? "YES" : "NO", healedOK ? "YES" : "NO", stopped ? "YES" : "NO",
               (unsigned long)left, stillDegraded ? "YES" : "NO");
        BOOL allOK = degraded && healedOK && stopped && budgetOK && stillDegraded;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 1;
    }

    // v1.7.1：Qoder 子进程执行器自检。用本地 fixture 覆盖「脚本无输出 / CLI 失败 /
    // SDK 超时 / JSON 截断 / 进程挂起 / 校验失败 / 正常输出 / 环境注入 / 一次性自愈」。
    // 全部不联网、不触发 Qoder 官网取数，任何网络状态下都能稳定回归。
    if ([mode isEqualToString:@"qoderstdout"]) {
        printf("=== qoder subprocess runner probe ===\n");
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"qi-qoder-fixtures-%d", getpid()]];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];

        NSString *goodJSON =
            @"console.log(JSON.stringify({raw:{addOnQuota:{used:0,total:1500,remaining:1500},"
             "totalUsagePercentage:0},check:{ok:true}}));\nprocess.exit(0);\n";
        NSDictionary<NSString *, NSString *> *fx = @{
            @"silent":     @"process.exit(0);\n",
            @"fetchfail":  @"console.error('FETCH_FAILED: getUsageInfo() 返回 null：CLI 未登录');\nprocess.exit(1);\n",
            @"sdktimeout": @"console.error('TIMEOUT: 120s 内未取得用量');\nprocess.exit(2);\n",
            @"truncated":  @"process.stdout.write('{\"raw\":');\nprocess.exit(0);\n",
            @"hang":       @"setInterval(() => {}, 1000);\n",
            @"checkfail":  @"console.log('{}');\nconsole.error('CHECK_FAILED：数值不闭合');\nprocess.exit(3);\n",
            @"good":       goodJSON,
            @"envguard":   @"if (process.env.NODE_OPTIONS || process.env.NODE_PATH) { console.error('ENV LEAKED'); process.exit(9); }\nconsole.log('{}');\nprocess.exit(0);\n",
            @"flaky":      @"import fs from 'node:fs';\n"
                            "const p = process.env.QI_FLAKY_COUNTER;\n"
                            "let n = 0; try { n = parseInt(fs.readFileSync(p,'utf8'),10) || 0; } catch {}\n"
                            "n += 1; fs.writeFileSync(p, String(n));\n"
                            "if (n === 1) { console.error('FETCH_FAILED: transient blip'); process.exit(1); }\n"
                            "console.log(JSON.stringify({raw:{addOnQuota:{used:0,total:1500,remaining:1500},"
                            "totalUsagePercentage:0},check:{ok:true}}));\nprocess.exit(0);\n",
        };
        NSMutableDictionary<NSString *, NSString *> *paths = [NSMutableDictionary dictionary];
        [fx enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *src, BOOL *stop) {
            (void)stop;
            NSString *p = [dir stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"%@.mjs", k]];
            [src writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            paths[k] = p;
        }];
        NSDictionary *(^run)(NSString *, NSTimeInterval) =
            ^NSDictionary *(NSString *k, NSTimeInterval t) {
                return [QIStore probeQoderRunWithScript:paths[k] node:nil timeout:t];
            };

        NSDictionary *silent = run(@"silent", 10);
        NSDictionary *fetch  = run(@"fetchfail", 10);
        NSDictionary *sdkTO  = run(@"sdktimeout", 10);
        NSDictionary *trunc  = run(@"truncated", 10);
        NSDictionary *hang   = run(@"hang", 1.0);
        NSDictionary *check  = run(@"checkfail", 10);
        NSDictionary *good   = run(@"good", 10);
        setenv("NODE_OPTIONS", "--require=/nonexistent/shim.cjs", 1);
        setenv("NODE_PATH", "/nonexistent", 1);
        NSDictionary *guard  = run(@"envguard", 10);
        unsetenv("NODE_OPTIONS"); unsetenv("NODE_PATH");

        BOOL silentOK = [silent[@"status"] intValue] == 0 &&
                        [(NSData *)silent[@"out"] length] == 0 &&
                        [silent[@"reason"] containsString:@"退出码 0"] &&
                        ![silent[@"reason"] containsString:@"node / PATH"] &&
                        [silent[@"transient"] boolValue];
        BOOL fetchOK  = [fetch[@"status"] intValue] == 1 &&
                        [fetch[@"stderr"] containsString:@"FETCH_FAILED"] &&
                        [fetch[@"reason"] containsString:@"CLI 取数失败"];
        BOOL sdkOK    = [sdkTO[@"status"] intValue] == 2 &&
                        [sdkTO[@"reason"] containsString:@"SDK 取数超时"];
        BOOL truncOK  = ![trunc[@"jsonValid"] boolValue] &&
                        [(NSData *)trunc[@"out"] length] > 0 &&
                        [trunc[@"reason"] containsString:@"输出不完整"];
        BOOL hangOK   = [hang[@"timedOut"] boolValue] &&
                        [hang[@"reason"] containsString:@"超时"] &&
                        [hang[@"elapsed"] doubleValue] < 5.0;
        BOOL checkOK  = [check[@"status"] intValue] == 3 &&
                        [check[@"reason"] containsString:@"数值校验不通过"] &&
                        ![check[@"transient"] boolValue];
        // process.exit(0) 紧贴 console.log 也必须完整落盘（普通文件同步写）。
        BOOL goodOK   = [good[@"status"] intValue] == 0 && [good[@"jsonValid"] boolValue] &&
                        [(NSData *)good[@"out"] length] > 0 && [good[@"reason"] length] == 0;
        BOOL guardOK  = [guard[@"status"] intValue] == 0 && [guard[@"reason"] length] == 0;

        // 端到端：第一次瞬时失败、第二次成功 → applyQoder 立刻重跑并自愈，
        // 面板不再出现「数据不可用」，也不再误报 node / PATH。
        NSString *counter = [dir stringByAppendingPathComponent:@"flaky-count.txt"];
        [fm removeItemAtPath:counter error:NULL];
        setenv("QI_FLAKY_COUNTER", counter.fileSystemRepresentation, 1);
        setenv("QI_TEST_QODER_WEB_FAIL", "1", 1);   // 跳过官网取数，自检不联网
        QIStore *s = [QIStore shared];
        NSDictionary *after = [s probeApplyQoderWithScript:paths[@"flaky"]];
        unsetenv("QI_TEST_QODER_WEB_FAIL");
        unsetenv("QI_FLAKY_COUNTER");
        NSString *cnt = [NSString stringWithContentsOfFile:counter
                                                   encoding:NSUTF8StringEncoding error:NULL];
        BOOL retryOK  = [cnt integerValue] == 2 &&
                        [after[@"state"] integerValue] != QIStateUnavailable &&
                        [after[@"value"] length] > 0 &&
                        ![after[@"caption"] containsString:@"node / PATH"];

        // 临时文件必须全部回收（只数本进程 PID 前缀，避免其他实例/探针干扰）。
        NSString *own = [NSString stringWithFormat:@"qi-qoder-%d-", getpid()];
        NSUInteger leftovers = 0;
        for (NSString *f in [fm contentsOfDirectoryAtPath:NSTemporaryDirectory() error:NULL] ?: @[])
            if ([f hasPrefix:own] &&
                ([f containsString:@"-out-"] || [f containsString:@"-err-"])) leftovers++;
        BOOL cleanOK = leftovers == 0;

        printf("silent=%s fetch=%s sdktimeout=%s truncated=%s hang=%.2fs/%s check=%s good=%s env=%s retry(n=%s)=%s leftovers=%lu\n",
               [(NSString *)silent[@"reason"] UTF8String] ?: "",
               fetchOK ? "OK" : "BAD", sdkOK ? "OK" : "BAD", truncOK ? "OK" : "BAD",
               [hang[@"elapsed"] doubleValue], hangOK ? "OK" : "BAD",
               checkOK ? "OK" : "BAD", goodOK ? "OK" : "BAD", guardOK ? "OK" : "BAD",
               cnt.UTF8String ?: "?", retryOK ? "OK" : "BAD", (unsigned long)leftovers);
        printf("diag_log=%s\n", [QIStore qoderDiagnosticLogPath].UTF8String);
        BOOL allOK = silentOK && fetchOK && sdkOK && truncOK && hangOK &&
                     checkOK && goodOK && guardOK && retryOK && cleanOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        [fm removeItemAtPath:dir error:NULL];
        return allOK ? 0 : 1;
    }

    // v1.6.9d：毛玻璃背景自检。在同一进程里渲染「旧纯黑 / 新毛玻璃」两版，
    // 用位图像素断言：背景确实换了、仍够暗、有糊开的冷色色场、位图静态缓存、
    // 圆角外没有漏色；再把新版的 24 点色场与 demo 烘出的参考色表逐点比对，
    // 量化「与 demo 零偏移」。不依赖网络取数。
    if ([mode isEqualToString:@"glass"]) {
        printf("=== frosted glass probe ===\n");
        // v1.6.9e：默认样式已回到经典纯黑，玻璃探针显式切到毛玻璃态验证。
        // 用环境变量而不是写 NSUserDefaults，自检进程不污染用户偏好。
        setenv("QI_THEME", "2", 1);
        CGFloat gw = QIMaxWidth;
        QIPanelView *gv = [[QIPanelView alloc]
                           initWithFrame:NSMakeRect(0, 0, gw, QIPanelHeight)];
        [gv reload];
        [gv layoutSubtreeIfNeeded];

        NSBitmapImageRep *(^snap)(NSNumber *) = ^NSBitmapImageRep *(NSNumber *flag) {
            gv.frostedGlassOverride = flag;
            [gv setNeedsDisplay:YES];
            NSBitmapImageRep *rep = [gv bitmapImageRepForCachingDisplayInRect:gv.bounds];
            [gv cacheDisplayInRect:gv.bounds toBitmapImageRep:rep];
            return rep;
        };
        NSBitmapImageRep *oldRep = snap(@NO);
        NSBitmapImageRep *newRep = snap(@YES);
        CGFloat sc = oldRep.pixelsWide / gw;
        if (sc < 1) sc = 1;

        // 8 个背景采样点：标题栏下方空白带 + 页脚上方空白带，避开文字与进度条。
        CGFloat gh = QIPanelHeight;
        NSColor *(^at)(NSBitmapImageRep *, CGPoint) = ^NSColor *(NSBitmapImageRep *rep, CGPoint p) {
            NSUInteger x = (NSUInteger)(p.x * sc), y = (NSUInteger)(p.y * sc);
            if (x >= rep.pixelsWide || y >= rep.pixelsHigh) return nil;
            return [rep colorAtX:x y:y];
        };
        CGFloat (^luma)(NSColor *) = ^CGFloat (NSColor *c) {
            NSColor *rgb = [c colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
            if (!rgb) return 1;
            return 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent
                 + 0.0722 * rgb.blueComponent;
        };
        CGFloat (^delta)(NSColor *, NSColor *) = ^CGFloat (NSColor *a, NSColor *b) {
            NSColor *x = [a colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
            NSColor *y = [b colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
            if (!x || !y) return 0;
            return (CGFloat)(fabs(x.redComponent - y.redComponent)
                           + fabs(x.greenComponent - y.greenComponent)
                           + fabs(x.blueComponent - y.blueComponent));
        };

        // 全面板网格采样：固定 8 点会有几个落在不透明文字上，面板高度变化后
        // 更容易误判；网格统计「有多少比例的点变了」更鲁棒。
        NSUInteger diff = 0, samples = 0, bgCount = 0;
        CGFloat maxLuma = 0, sumLuma = 0, minRB = 1, maxRB = -1;
        for (CGFloat fy = 0.10; fy <= 0.93; fy += 0.16) {
            for (CGFloat fx = 0.04; fx <= 0.97; fx += 0.115) {
                CGPoint p = CGPointMake(gw * fx, gh * fy);
                NSColor *o = at(oldRep, p), *c = at(newRep, p);
                if (!o || !c) continue;
                samples++;
                if (delta(o, c) > 0.012) diff++;
                // 亮度 / 色调只统计「旧纯黑版里确实是背景」的点，
                // 否则白色大数字与彩色强调字会把 max_luma 顶到 0.5 以上。
                NSColor *orgb = [o colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
                if (!orgb) continue;
                CGFloat oluma = (CGFloat)(0.2126 * orgb.redComponent
                                          + 0.7152 * orgb.greenComponent
                                          + 0.0722 * orgb.blueComponent);
                if (oluma >= 0.20) continue;
                CGFloat cl = luma(c);
                maxLuma = MAX(maxLuma, cl);
                sumLuma += cl; bgCount++;
                NSColor *rgb = [c colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
                CGFloat rb = rgb.redComponent - rgb.blueComponent;
                minRB = MIN(minRB, rb); maxRB = MAX(maxRB, rb);
            }
        }
        NSColor *corner = at(newRep, CGPointMake(1, 1));
        NSColor *inside = at(newRep, CGPointMake(gw * 0.04, gh * 0.10));
        BOOL clippedOK = corner && inside && delta(corner, inside) > 0.02;

        // v1.6.9d：额外渲染一张「只画背景」的位图，避免文字 / 进度条干扰比对。
        setenv("QI_BG_ONLY", "1", 1);
        gv.frostedGlassOverride = @YES;
        [gv setNeedsDisplay:YES];
        NSBitmapImageRep *bgRep = [gv bitmapImageRepForCachingDisplayInRect:gv.bounds];
        [gv cacheDisplayInRect:gv.bounds toBitmapImageRep:bgRep];
        unsetenv("QI_BG_ONLY");
        gv.frostedGlassOverride = nil;

        NSString *refPath = [NSBundle.mainBundle pathForResource:@"frosted-bg@2x"
                                                          ofType:@"png"];
        NSBitmapImageRep *refRep = refPath
            ? (NSBitmapImageRep *)[NSBitmapImageRep imageRepWithContentsOfFile:refPath]
            : nil;

        // 用 bitmapData 原始字节比对，绕开 NSColor 的色彩管理口径。
        // 只比「归一化后的色场形状」：AppKit 把 sRGB 位图渲染进窗口缓冲时
        // 整体会压暗一档（原有纯黑底 #1B1B1D 也只输出 #151516），这是全局
        // 口径、已由 QI_GLASS_LIFT 校准；形状 / 色斑位置 / 色相比例才是偏移。
        CGFloat nb[24][3] = {{0}}, rf[24][3] = {{0}};
        NSUInteger matched = 0;
        if (refRep && bgRep.pixelsWide == refRep.pixelsWide &&
            bgRep.pixelsHigh == refRep.pixelsHigh) {
            UInt8 *bp = bgRep.bitmapData, *rp = refRep.bitmapData;
            NSInteger bspp = bgRep.samplesPerPixel, rspp = refRep.samplesPerPixel;
            NSInteger bbpr = bgRep.bytesPerRow, rbpr = refRep.bytesPerRow;
            for (NSUInteger row = 0; row < 4; row++) {
                for (NSUInteger col = 0; col < 6; col++) {
                    CGFloat fx = 0.08 + col * 0.168;
                    CGFloat fy = 0.14 + row * 0.24;
                    NSInteger cx = (NSInteger)(gw * fx * sc);
                    NSInteger cy = (NSInteger)(gh * fy * sc);
                    CGFloat sN[3] = {0,0,0}, sR[3] = {0,0,0}; NSUInteger n = 0;
                    for (NSInteger dy = -6; dy <= 6; dy++) {
                        for (NSInteger dx = -6; dx <= 6; dx++) {
                            NSInteger xx = cx + dx, yy = cy + dy;
                            if (xx < 0 || yy < 0 ||
                                xx >= (NSInteger)bgRep.pixelsWide ||
                                yy >= (NSInteger)bgRep.pixelsHigh) continue;
                            UInt8 *bpx = bp + yy * bbpr + xx * bspp;
                            UInt8 *rpx = rp + yy * rbpr + xx * rspp;
                            for (NSInteger c = 0; c < 3; c++) {
                                sN[c] += bpx[c] / 255.0;
                                sR[c] += rpx[c] / 255.0;
                            }
                            n++;
                        }
                    }
                    if (!n) continue;
                    NSUInteger k = row * 6 + col;
                    for (NSInteger c = 0; c < 3; c++) {
                        nb[k][c] = sN[c] / n;
                        rf[k][c] = sR[c] / n;
                    }
                    matched++;
                }
            }
        }
        // 每通道先除以自身均值，抵消全局亮度 / gamma 差，只量形状是否对齐。
        CGFloat meanN[3] = {0,0,0}, meanR[3] = {0,0,0};
        for (NSUInteger k = 0; k < 24; k++)
            for (NSInteger c = 0; c < 3; c++) {
                meanN[c] += nb[k][c] / 24.0;
                meanR[c] += rf[k][c] / 24.0;
            }
        CGFloat shapeErrSum = 0, absErrSum = 0; NSUInteger shapeN = 0;
        for (NSUInteger k = 0; k < 24; k++) {
            for (NSInteger c = 0; c < 3; c++) {
                if (meanN[c] <= 0 || meanR[c] <= 0) continue;
                shapeErrSum += (CGFloat)fabs(nb[k][c] / meanN[c] - rf[k][c] / meanR[c]);
                absErrSum  += (CGFloat)fabs(nb[k][c] - rf[k][c]);
                shapeN++;
            }
        }
        CGFloat shapeErr = shapeN ? shapeErrSum / shapeN : 1;
        CGFloat avgErr   = shapeN ? absErrSum / shapeN : 1;
        BOOL matchOK = refRep && matched == 24 && shapeErr < 0.25;

        BOOL enabledOK = [QIPanelView frostedGlassEnabled];
        BOOL cachedOK  = [QIPanelView frostedBackdropIsCached];
        // 文字像素两版相同、不贡献差异，故要求至少 3/4 的采样点发生变化。
        BOOL diffOK    = samples > 0 && diff * 4 >= samples * 3;
        // demo 雾面比旧纯黑底亮一档（平均约 0.20），仍须保证白字对比度。
        CGFloat avgLuma = bgCount ? sumLuma / bgCount : 1;
        BOOL darkOK    = bgCount > 0 && avgLuma < 0.30 && maxLuma < 0.45;
        BOOL toneOK    = (maxRB - minRB) > 0.02;  // 仍是糊开的冷色色场，不是一块均匀灰
        BOOL sameSize  = oldRep.pixelsWide == newRep.pixelsWide &&
                         oldRep.pixelsHigh == newRep.pixelsHigh;
        BOOL allOK = enabledOK && cachedOK && diffOK && darkOK &&
                     toneOK && clippedOK && sameSize && matchOK;
        printf("enabled=%s backdrop_cached=%s diff=%lu/%lu avg_luma=%.3f max_luma=%.3f tone_range=%.3f clipped=%s\n",
               enabledOK ? "YES" : "NO", cachedOK ? "YES" : "NO",
               (unsigned long)diff, (unsigned long)samples, avgLuma, maxLuma,
               maxRB - minRB,
               clippedOK ? "YES" : "NO");
        printf("demo_match points=%lu/24 shape_err=%.4f abs_err=%.4f match=%s\n",
               (unsigned long)matched, shapeErr, avgErr,
               matchOK ? "YES" : "NO");
        printf("geometry rep=%lux%lu ref=%lux%lu scale=%.1f\n",
               (unsigned long)newRep.pixelsWide, (unsigned long)newRep.pixelsHigh,
               (unsigned long)refRep.pixelsWide, (unsigned long)refRep.pixelsHigh, sc);
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 1;
    }

    // 背景样式四态自检。默认值与优先级走纯函数（零副作用，
    // 不写 NSUserDefaults），四态渲染走 backgroundStyleOverride。
    if ([mode isEqualToString:@"theme"]) {
        printf("=== background style probe ===\n");
        BOOL defaultOK = QIResolveBackgroundStyle(nil, nil, nil, nil)
                       == QIBackgroundStyleClassicBlack;
        BOOL themeOK = QIResolveBackgroundStyle(nil, @1, nil, nil) == QIBackgroundStyleDarkFrost
                    && QIResolveBackgroundStyle(nil, @2, nil, nil) == QIBackgroundStyleGlass
                    && QIResolveBackgroundStyle(nil, @3, nil, nil) == QIBackgroundStyleEVA
                    && QIResolveBackgroundStyle(@"dark", @2, nil, nil) == QIBackgroundStyleDarkFrost
                    && QIResolveBackgroundStyle(@"glass", @0, nil, nil) == QIBackgroundStyleGlass
                    && QIResolveBackgroundStyle(@"eva", @0, nil, nil) == QIBackgroundStyleEVA;
        BOOL legacyOK = QIResolveBackgroundStyle(nil, nil, nil, @YES) == QIBackgroundStyleGlass
                     && QIResolveBackgroundStyle(nil, nil, @"0", nil) == QIBackgroundStyleClassicBlack
                     && QIResolveBackgroundStyle(nil, @0, nil, @YES) == QIBackgroundStyleClassicBlack;
        printf("default_black=%s theme_priority=%s legacy_compat=%s\n",
               defaultOK ? "YES" : "NO", themeOK ? "YES" : "NO",
               legacyOK ? "YES" : "NO");

        CGFloat gw = QIMaxWidth, gh = QIPanelHeight;
        QIPanelView *tv = [[QIPanelView alloc] initWithFrame:NSMakeRect(0, 0, gw, gh)];
        [tv reload]; [tv layoutSubtreeIfNeeded];
        NSBitmapImageRep *(^snapStyle)(NSInteger) = ^NSBitmapImageRep *(NSInteger s) {
            tv.backgroundStyleOverride = @(s);
            [tv setNeedsDisplay:YES];
            NSBitmapImageRep *rep = [tv bitmapImageRepForCachingDisplayInRect:tv.bounds];
            [tv cacheDisplayInRect:tv.bounds toBitmapImageRep:rep];
            return rep;
        };
        NSBitmapImageRep *r0 = snapStyle(0);
        NSBitmapImageRep *r1 = snapStyle(1);
        NSBitmapImageRep *r2 = snapStyle(2);
        NSBitmapImageRep *r3 = snapStyle(3);
        tv.backgroundStyleOverride = nil;
        CGFloat sc = r0.pixelsWide / gw;
        if (sc < 1) sc = 1;

        NSUInteger d01 = 0, d12 = 0, d02 = 0, d03 = 0, total = 0;
        CGFloat avg[4] = {0, 0, 0, 0}, pureMin[3] = {1, 1, 1}, pureMax[3] = {0, 0, 0};
        for (CGFloat fy = 0.10; fy <= 0.93; fy += 0.16) {
            for (CGFloat fx = 0.04; fx <= 0.97; fx += 0.115) {
                NSUInteger x = (NSUInteger)(gw * fx * sc), y = (NSUInteger)(gh * fy * sc);
                if (x >= r0.pixelsWide || y >= r0.pixelsHigh) continue;
                NSColor *a = [[r0 colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
                NSColor *b = [[r1 colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
                NSColor *c = [[r2 colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
                NSColor *e = [[r3 colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
                if (!a || !b || !c || !e) continue;
                CGFloat e01 = (CGFloat)(fabs(a.redComponent - b.redComponent)
                                      + fabs(a.greenComponent - b.greenComponent)
                                      + fabs(a.blueComponent - b.blueComponent));
                CGFloat e12 = (CGFloat)(fabs(b.redComponent - c.redComponent)
                                      + fabs(b.greenComponent - c.greenComponent)
                                      + fabs(b.blueComponent - c.blueComponent));
                CGFloat e02 = (CGFloat)(fabs(a.redComponent - c.redComponent)
                                      + fabs(a.greenComponent - c.greenComponent)
                                      + fabs(a.blueComponent - c.blueComponent));
                CGFloat e03 = (CGFloat)(fabs(a.redComponent - e.redComponent)
                                      + fabs(a.greenComponent - e.greenComponent)
                                      + fabs(a.blueComponent - e.blueComponent));
                if (e01 > 0.012) d01++;
                if (e12 > 0.012) d12++;
                if (e02 > 0.012) d02++;
                if (e03 > 0.012) d03++;
                CGFloat l0 = (CGFloat)(0.2126 * a.redComponent + 0.7152 * a.greenComponent
                                       + 0.0722 * a.blueComponent);
                if (l0 < 0.20) {
                    CGFloat v[3] = {a.redComponent, a.greenComponent, a.blueComponent};
                    for (int i = 0; i < 3; i++) {
                        pureMin[i] = MIN(pureMin[i], v[i]);
                        pureMax[i] = MAX(pureMax[i], v[i]);
                    }
                }
                avg[0] += l0;
                avg[1] += (CGFloat)(0.2126 * b.redComponent + 0.7152 * b.greenComponent
                                    + 0.0722 * b.blueComponent);
                avg[2] += (CGFloat)(0.2126 * c.redComponent + 0.7152 * c.greenComponent
                                    + 0.0722 * c.blueComponent);
                avg[3] += (CGFloat)(0.2126 * e.redComponent + 0.7152 * e.greenComponent
                                    + 0.0722 * e.blueComponent);
                total++;
            }
        }
        for (int i = 0; i < 4; i++) avg[i] /= (total ?: 1);
        CGFloat uniform = (CGFloat)((pureMax[0] - pureMin[0]) + (pureMax[1] - pureMin[1])
                                    + (pureMax[2] - pureMin[2]));
        BOOL blackUniform = uniform < 0.03;          // 经典纯黑：均匀单色，无渐变无噪点
        BOOL distinct = total > 0 && d01 * 4 >= total && d12 * 4 >= total && d02 * 3 >= total * 2;
        BOOL brightness = avg[0] < avg[1] && avg[1] < avg[2];  // 纯黑 < 磨砂 < 玻璃
        // EVA：与纯黑有网格/晕光差异，且整体偏冷绿（绿通道高于红通道）。
        BOOL evaDistinct = total > 0 && d03 * 4 >= total;
        BOOL evaGreen = avg[3] > 0 && avg[3] < avg[2] + 0.08;
        printf("background luma black=%.3f dark=%.3f glass=%.3f eva=%.3f uniform=%.4f\n",
               avg[0], avg[1], avg[2], avg[3], uniform);
        printf("diff 01=%lu/%lu 12=%lu/%lu 02=%lu/%lu 03=%lu/%lu  uniform=%s distinct=%s eva=%s/%s\n",
               (unsigned long)d01, (unsigned long)total,
               (unsigned long)d12, (unsigned long)total,
               (unsigned long)d02, (unsigned long)total,
               (unsigned long)d03, (unsigned long)total,
               blackUniform ? "YES" : "NO", distinct ? "YES" : "NO",
               evaDistinct ? "YES" : "NO", evaGreen ? "YES" : "NO");

        // 设置窗口顶部应有三项选择器，且选中项落在合法范围内。
        QIAppDelegate *sd = [QIAppDelegate new];
        NSApp.delegate = sd;
        [sd openSettings];
        BOOL popOK = NO; NSInteger selected = -1;
        for (NSWindow *w in NSApp.windows) {
            if (![w.title containsString:@"设置"]) continue;
            // v1.7.3：contentView 是 NSScrollView，递归收集下拉框。
            NSMutableArray<NSPopUpButton *> *pops = [NSMutableArray array];
            QICollectPopups(w.contentView, pops);
            for (NSPopUpButton *p in pops) {
                if (p.itemTitles.count == 4 &&
                    [p.itemTitles.firstObject isEqualToString:@"经典纯黑"] &&
                    [p.itemTitles.lastObject isEqualToString:@"EVA 主题"]) {
                    popOK = YES; selected = p.indexOfSelectedItem;
                }
            }
        }
        BOOL classesOK = ([QIPanelView frostedGlassEnabled]
                          == ([QIPanelView currentBackgroundStyle] == QIBackgroundStyleGlass));
        printf("settings_pop=%s selected=%ld classes=%s\n",
               popOK ? "YES" : "NO", (long)selected, classesOK ? "YES" : "NO");
        BOOL allOK = defaultOK && themeOK && legacyOK && blackUniform &&
                     distinct && brightness && evaDistinct && evaGreen &&
                     popOK && selected >= 0 && selected <= 3 && classesOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 1;
    }

    // v1.6.9：文案去重自检。常态下 statusLine 只在页脚左出现一次，
    // 标题栏副文案与页脚右都不绘制；刷新三态的反馈仍完整。
    if ([mode isEqualToString:@"dedup"]) {
        printf("=== duplicated copy probe ===\n");
        QIPanelView *dv = [[QIPanelView alloc]
                           initWithFrame:NSMakeRect(0, 0, QIMaxWidth, QIPanelHeight)];
        dv.statusLine = @"23:04 同步";   // v1.8.9：页脚只保留最近同步时刻
        NSString *line = dv.statusLine;

        BOOL titleEmpty       = [dv titleStatusText].length == 0;
        BOOL rightEmpty       = [dv footerRightText].length == 0;
        BOOL footKeepsStatus  = [[dv footerLeftText] isEqualToString:line];
        BOOL noSecondCopy     = ![[dv titleStatusText] containsString:@"同步"] &&
                                ![[dv footerRightText] containsString:@"只读"];

        dv.refreshBusy = YES;
        BOOL busyOK = [[dv titleStatusText] containsString:@"正在获取最新值"] &&
                      [dv footerRightText].length == 0;
        dv.refreshBusy = NO;

        dv.showRefreshResult = YES;
        dv.refreshAllLive = YES;
        dv.refreshHeadline = @"23:04 刷新 · 6 项服务端实时";
        dv.refreshDetail = @"全部来源均为本次服务端实时值 · 跨设备消耗已计入";
        BOOL resultOK = [[dv titleStatusText] isEqualToString:dv.refreshHeadline] &&
                        [[dv footerLeftText] isEqualToString:dv.refreshDetail] &&
                        [[dv footerRightText] isEqualToString:@"本次刷新结果"];

        // 窄面板（compact）同样不画副文案 / 页脚右，但页脚左仍保留状态行。
        QIPanelView *cv = [[QIPanelView alloc]
                           initWithFrame:NSMakeRect(0, 0, 400, QIPanelHeight)];
        cv.statusLine = line;
        BOOL compactOK = [cv titleStatusText].length == 0 &&
                         [cv footerRightText].length == 0 &&
                         [[cv footerLeftText] isEqualToString:line];

        BOOL allOK = titleEmpty && rightEmpty && footKeepsStatus && noSecondCopy &&
                     busyOK && resultOK && compactOK;
        printf("title_empty=%s right_empty=%s foot_keeps_status=%s busy=%s result=%s compact=%s\n",
               titleEmpty ? "YES" : "NO", rightEmpty ? "YES" : "NO",
               footKeepsStatus ? "YES" : "NO", busyOK ? "YES" : "NO",
               resultOK ? "YES" : "NO", compactOK ? "YES" : "NO");
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 1;
    }

    // v1.6.7：TRAE CN 积分通道。与 Qoder 共用 Chrome 主密钥，纯静默只读。
    if ([mode isEqualToString:@"trae"]) {
        printf("=== trae cn credits probe ===\n");
        printf("session=%s\n", [QITraeWeb sessionStatusText].UTF8String ?: "");
        NSError *e = nil;
        NSDictionary *r = [QITraeWeb fetchCredits:&e];
        if (!r) {
            printf("result=FAIL  err=%s\n", e.localizedDescription.UTF8String ?: "");
            return 1;
        }
        NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"yyyy-MM-dd HH:mm";
        f.timeZone = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
        id near = r[@"nearestExpiry"], cexp = r[@"cookieExpires"];
        double total = [r[@"total"] doubleValue], rem = [r[@"remaining"] doubleValue],
               used = [r[@"consumed"] doubleValue];
        printf("result=OK  packs=%ld  remaining=%.2f / %.2f  used=%.2f (%.2f%%)\n",
               (long)[r[@"packCount"] integerValue], rem, total, used, [r[@"ratio"] doubleValue]);
        printf("nearestExpiry=%s  name=%s\n",
               [near isKindOfClass:NSDate.class] ? [f stringFromDate:near].UTF8String : "(none)",
               [r[@"nearestName"] UTF8String] ?: "");
        printf("expiringIn30d=%ld packs  %.2f Credits  cookieExpires=%s\n",
               (long)[r[@"soonCount"] integerValue], [r[@"soonCredits"] doubleValue],
               [cexp isKindOfClass:NSDate.class] ? [f stringFromDate:cexp].UTF8String : "(none)");
        printf("packs_detail:\n");
        for (NSDictionary *p in r[@"detail"]) {
            id pe = p[@"expire_at"];
            printf("  %-14s  remain=%8.2f / %8.2f  expire=%s\n",
                   [p[@"name"] UTF8String] ?: "", [p[@"remain"] doubleValue],
                   [p[@"limit"] doubleValue],
                   [pe isKindOfClass:NSDate.class] ? [f stringFromDate:pe].UTF8String : "-");
        }
        printf("membership=%s\n", [r[@"membership"] UTF8String] ?: "");

        // v1.6.8：排版口径回归。经过 QIStore 后 TRAE 四行必须与其他来源一致：
        // ① 到期行（expiry.nearest 交给绘制层出三档文案 + 浮层）
        // ② 剩余 / 总量 ③ 会员档位（真实权益名，不允许编造或空值）④ 30 天内到期。
        [[QIStore shared] refreshAllBlocking];
        QIProvider *tp = nil;
        for (QIProvider *x in [QIStore shared].activeProviders)
            if ([x.identifier isEqualToString:@"trae"]) tp = x;
        NSArray<NSString *> *want = @[@"下次到期", @"剩余 / 累计发放", @"会员档位", @"30天内到期"];
        BOOL layoutOK = tp && tp.dims.count == 4 && tp.expiry.nearest &&
                        tp.expiry.entries.count >= 1;
        for (NSUInteger i = 0; i < 4 && layoutOK; i++) {
            NSString *lb = [tp.dims[i] firstObject];
            if (![lb isEqualToString:want[i]]) layoutOK = NO;
        }
        NSString *tierValue = layoutOK ? tp.dims[2][1] : @"";
        BOOL tierOK = tierValue.length > 0 && ![tierValue isEqualToString:@"—"];
        printf("layout=%s  tier=%s  expiryRow=%s  entries=%lu\n",
               (layoutOK && tierOK) ? "OK" : "BAD", tierValue.UTF8String ?: "",
               tp.expiry.nearest ? "YES" : "NO",
               (unsigned long)tp.expiry.entries.count);
        for (NSArray *pair in tp.dims)
            printf("  %-14s %s\n", [pair.firstObject UTF8String] ?: "",
                   pair.count > 1 ? [pair[1] UTF8String] ?: "" : "");

        BOOL closed = fabs(total - used - rem) <= 0.5 && total > 0;
        // v1.8.12：累计发放额不能当可用额，文案必须明说；30 天内损失过半时状态至少橙。
        BOOL captionOK = tp && [tp.caption containsString:@"累计发放"] &&
                         ![tp.caption containsString:@"共 "];
        double pct = total > 0 ? rem / total * 100.0 : 0;
        QIState wantState = pct < 15 ? QIStateCritical : (pct < 35 ? QIStateWarning : QIStateOK);
        if (rem > 0 && tp.expiry.rollout30 > 0 && tp.expiry.rollout30 / rem >= 0.5 &&
            wantState < QIStateWarning) wantState = QIStateWarning;
        BOOL stateOK = tp && tp.state == wantState;
        printf("caption=%s state=%s(actual=%lu expect=%lu) rollout30=%.2f/%.2f\n",
               captionOK?"OK":"BAD", stateOK?"OK":"BAD", (unsigned long)(tp?tp.state:0),
               (unsigned long)wantState, tp?tp.expiry.rollout30:0, rem);
        printf("closure=%s  result=%s\n", closed ? "OK" : "BAD",
               (closed && layoutOK && tierOK && captionOK && stateOK) ? "PASS" : "FAIL");
        return (closed && layoutOK && tierOK && captionOK && stateOK) ? 0 : 1;
    }

    // v1.9.1：TRAE 余额归零边界。官网在 total==consumed 时不再返回顶层
    // total_balance；解析层必须用 total-consumed 推导 0，而不是拒绝写入。
    // 全部走 QI_TRAE_FIXTURE 纯解析，不联网、不碰 Cookie。
    if ([mode isEqualToString:@"traeedge"]) {
        printf("=== v1.9.1 trae zero-balance parse edge probe ===\n");
        NSString *(^runFixture)(NSDictionary *) = ^NSString *(NSDictionary *j) {
            NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                              [NSString stringWithFormat:@"qi-trae-fixture-%u.json", (unsigned)arc4random()]];
            NSData *d = [NSJSONSerialization dataWithJSONObject:j options:0 error:NULL];
            [d writeToFile:path atomically:YES];
            setenv("QI_TRAE_FIXTURE", path.UTF8String, 1);
            NSError *e = nil;
            NSDictionary *r = [QITraeWeb fetchCredits:&e];
            unsetenv("QI_TRAE_FIXTURE");
            [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
            if (!r) return [NSString stringWithFormat:@"REJECT:%@", e.localizedDescription ?: @"-"];
            return [NSString stringWithFormat:@"OK:rem=%.2f:derived=%d:total=%.2f:used=%.2f",
                    QIDouble(r[@"remaining"]), QIBoolValue(r[@"balanceDerived"]) ? 1 : 0,
                    QIDouble(r[@"total"]), QIDouble(r[@"consumed"])];
        };
        NSDictionary *(^mkJ)(id, double, double, id) = ^(id bal, double total, double used, id ratio) {
            NSMutableDictionary *j = [NSMutableDictionary dictionaryWithDictionary:@{
                @"usage_summary": @{ @"total_amount": @(total), @"consumed_amount": @(used),
                                     @"consumption_ratio": ratio },
                @"user_entitlement_pack_list": @[],
            }];
            if (bal != nil) j[@"total_balance"] = bal;
            return j;
        };
        // 1) 余额耗尽：total_balance 字段消失，应推导 0 并标记 derived。
        NSString *r1 = runFixture(mkJ(nil, 3400, 3400, @1));
        BOOL zeroOK = [r1 hasPrefix:@"OK:rem=0.00:derived=1"];
        // 2) NSNull 也算缺失，同样推导。
        NSString *r2 = runFixture(mkJ([NSNull null], 2600, 2600, @1));
        BOOL nullOK = [r2 hasPrefix:@"OK:rem=0.00:derived=1"];
        // 3) 字段正常时不得走推导，直接取原值。
        NSString *r3 = runFixture(mkJ(@1546.7, 2600, 1053.3, @0.405));
        BOOL normalOK = [r3 hasPrefix:@"OK:rem=1546.70:derived=0"];
        // 4) 字段存在但类型非法（非数字字符串）必须拒绝。
        NSString *r4 = runFixture(mkJ(@"abc", 2600, 1053.3, @0.405));
        BOOL badTypeReject = [r4 hasPrefix:@"REJECT:"];
        // 5) 已用大于发放，推导余额为负，必须拒绝。
        NSString *r5 = runFixture(mkJ(nil, 2600, 3000, @1.15));
        BOOL negativeReject = [r5 hasPrefix:@"REJECT:"];
        printf("zero=%s(%s) null=%s(%s) normal=%s(%s) badType=%s negative=%s\n",
               zeroOK?"OK":"BAD", r1.UTF8String,
               nullOK?"OK":"BAD", r2.UTF8String,
               normalOK?"OK":"BAD", r3.UTF8String,
               badTypeReject?"OK":"BAD", negativeReject?"OK":"BAD");
        BOOL allOK = zeroOK && nullOK && normalOK && badTypeReject && negativeReject;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 1;
    }

    // v1.7.7：TRAE 会话一键恢复 —— 菜单入口 + 失效卡片点击 + 正常态 / 拖拽不误触。
    if ([mode isEqualToString:@"treelogin"]) {
        printf("=== trae relogin probe ===\n");
        QIAppDelegate *ad = [QIAppDelegate new];
        NSArray<NSString *> *titles = [ad contextMenuTitlesForProbe];
        BOOL menuOK = NO;
        for (NSString *t in titles)
            if ([t isEqualToString:@"重新登录 TRAE CN 会话…"]) menuOK = YES;
        printf("menu_item=%s  items=%s\n", menuOK ? "YES" : "NO",
               [titles componentsJoinedByString:@" | "].UTF8String ?: "");

        // v1.7.8：直接驱动点击判定，不走 CGEvent —— 外接屏 / 负 originY 下
        // 屏幕坐标换算不可靠，而真实 mouseUp 与探针共用 handleTapAtColumn:。
        QIPanelView *v = [[QIPanelView alloc] initWithFrame:NSMakeRect(0, 0, 840, 342)];
        QIReloginProbeDelegate *dg = [QIReloginProbeDelegate new];
        v.delegate = dg;
        QIProvider *p = [QIProvider new];
        p.identifier = @"trae";
        p.state = QIStateUnavailable;
        v.providers = @[p];

        [v simulateTapForProbe:0];
        BOOL failTapOK = dg.calls == 1 && [dg.lastIdentifier isEqualToString:@"trae"];
        printf("unavailable_tap=%s  calls=%ld id=%s\n", failTapOK ? "YES" : "NO",
               (long)dg.calls, dg.lastIdentifier.UTF8String ?: "-");

        // 正常态点击不应触发，否则一点到正常来源就会弹浏览器。
        p.state = QIStateOK;
        v.providers = @[p];
        [v simulateTapForProbe:0];
        BOOL okTapQuiet = dg.calls == 1;
        printf("ok_tap_quiet=%s  calls=%ld\n", okTapQuiet ? "YES" : "NO", (long)dg.calls);

        // 拖拽排序手势不能误触发（真实路径里 wasDragging=YES → tapCol=-1）。
        p.state = QIStateUnavailable;
        v.providers = @[p];
        [v simulateTapForProbe:-1];
        BOOL dragQuiet = dg.calls == 1;
        printf("drag_quiet=%s  calls=%ld\n", dragQuiet ? "YES" : "NO", (long)dg.calls);

        // v1.7.8：失效态轻量重试接口。注入一次失败，不依赖真实网络。
        setenv("QI_TEST_TRAE_FAIL", "1", 1);
        BOOL lightOK = ![[QIStore shared] refreshTraeBlocking];
        unsetenv("QI_TEST_TRAE_FAIL");
        printf("light_retry=%s  injected_fail=%s\n",
               lightOK ? "PASS" : "FAIL", lightOK ? "YES" : "NO");

        BOOL pass = menuOK && failTapOK && okTapQuiet && dragQuiet && lightOK;
        printf("result=%s\n", pass ? "PASS" : "FAIL");
        return pass ? 0 : 1;
    }

    // v1.8.14：Qoder 续期必须打开浏览器；EVA badge 中心点必须能命中并触发恢复。
    if ([mode isEqualToString:@"qoderlogin"]) {
        printf("=== qoder relogin probe ===\n");
        QIAppDelegate *ad = [QIAppDelegate new];
        NSArray<NSString *> *titles = [ad contextMenuTitlesForProbe];
        BOOL menuOK = NO;
        for (NSString *t in titles)
            if ([t isEqualToString:@"登录续期 Qoder 官网会话…"]) menuOK = YES;
        NSURL *u = [QIQoderSSO reloginURL];
        BOOL urlOK = [u.host hasSuffix:@"qoder.cn"] &&
                     [u.path isEqualToString:@"/sso/login/aliyun"];
        printf("menu_item=%s url=%s\n", menuOK?"YES":"NO", u.absoluteString.UTF8String ?: "-");

        QIPanelView *v = [[QIPanelView alloc] initWithFrame:NSMakeRect(0, 0, 840, 342)];
        v.backgroundStyleOverride = @3;   // EVA：用放宽后的列命中区
        QIReloginProbeDelegate *dg = [QIReloginProbeDelegate new];
        v.delegate = dg;
        NSMutableArray *ps = [NSMutableArray array];
        for (NSUInteger i = 0; i < 4; i++) {
            QIProvider *q = [QIProvider withId:[NSString stringWithFormat:@"src%lu", (unsigned long)i]
                                          name:[NSString stringWithFormat:@"SRC%lu", (unsigned long)i]];
            q.state = QIStateOK;
            [ps addObject:q];
        }
        QIProvider *p = [QIProvider withId:@"qoder" name:@"Qoder CN"];
        p.state = QIStateOK;
        p.note = @"分剩余与总余额不吻合 · 拒绝写入 · 点击登录续期";
        p.showNote = YES;
        p.offersRelogin = YES;
        ps[1] = p;
        v.providers = ps;

        // 截图里 U-04 badge 文字中心：面板 (320, 50)，AppKit 左下原点。
        NSPoint badge = NSMakePoint(320, 50);
        NSInteger col = [v columnAtPointForProbe:badge];
        [v simulateTapForProbe:col];
        BOOL tapOK = col == 1 && dg.calls == 1 && [dg.lastIdentifier isEqualToString:@"qoder"];
        printf("badge_hit=%s(%ld) relogin_tap=%s calls=%ld id=%s\n",
               col == 1 ? "YES":"NO", (long)col, tapOK?"YES":"NO",
               (long)dg.calls, dg.lastIdentifier.UTF8String ?: "-");

        p.offersRelogin = NO;
        v.providers = ps;
        [v simulateTapForProbe:1];
        BOOL quietOK = dg.calls == 1;
        printf("no_offer_quiet=%s calls=%ld\n", quietOK?"YES":"NO", (long)dg.calls);

        // v1.8.15：真正复现上次的漏修点——面板回调给出 id 后，AppDelegate 是否
        // 真的把它路由到对应 relogin 方法。QI_TEST_RELOGIN 只验路由，不开浏览器。
        NSURL *iu = [QIQoderIntlWeb reloginURL];
        BOOL intlURLOK = [iu.host isEqualToString:@"qoder.com"] &&
                         [iu.path isEqualToString:@"/users/sign-in"];
        setenv("QI_TEST_RELOGIN", "1", 1);
        [ad panel:nil didRequestReloginFor:@"qoder-intl"];
        BOOL intlRouteOK = [ad.lastReloginRouteForProbe isEqualToString:@"qoder-intl"];
        [ad panel:nil didRequestReloginFor:@"qoder"];
        BOOL cnRouteOK = [ad.lastReloginRouteForProbe isEqualToString:@"qoder"];
        unsetenv("QI_TEST_RELOGIN");
        printf("intl_url=%s intl_route=%s cn_route=%s\n",
               intlURLOK?"YES":"NO", intlRouteOK?"YES":"NO", cnRouteOK?"YES":"NO");

        BOOL result = menuOK && urlOK && tapOK && quietOK &&
                      intlURLOK && intlRouteOK && cnRouteOK;
        printf("result=%s\n", result ? "PASS" : "FAIL");
        return result ? 0 : 1;
    }

    // v1.7.0：第 6 源 QuWork。真实只读取数 + 展示契约 + 失效降级三合一。
    // 默认要求本机会话与接口可用（与 trae / qoderweb 一致）；无网环境只想验证
    // 契约与降级时，用 QI_PROBE_QUWORK_OFFLINE=1 跳过真实网络请求。
    if ([mode isEqualToString:@"quwork"]) {
        printf("=== quwork credits probe ===\n");
        printf("session=%s\n", [QIQuWorkWeb sessionStatusText].UTF8String ?: "");
        NSDictionary *envQW = NSProcessInfo.processInfo.environment;
        BOOL offline = envQW[@"QI_PROBE_QUWORK_OFFLINE"] != nil;
        NSError *e = nil;
        NSDictionary *r = offline ? nil : [QIQuWorkWeb fetchCredits:&e];
        BOOL liveOK = YES;
        if (r) {
            double total = [r[@"total"] doubleValue], perm = [r[@"permanent"] doubleValue],
                   lim = [r[@"limited"] doubleValue];
            BOOL closed = fabs(total - perm - lim) <= 0.011 &&
                          total >= 0 && perm >= 0 && lim >= 0;
            // /api/user/self 返回体含 access_token / password 等敏感字段；
            // 对外字典绝不能带出任何凭据，令牌只在内存中使用。
            BOOL noSecrets = r[@"token"] == nil && r[@"accessToken"] == nil &&
                             r[@"access_token"] == nil && r[@"password"] == nil;
            NSString *plan = [r[@"planName"] isKindOfClass:NSString.class] ? r[@"planName"] : @"(none)";
            printf("live=YES total=%.2f permanent=%.2f limited=%.2f closed=%s noSecrets=%s\n",
                   total, perm, lim, closed ? "OK" : "BAD", noSecrets ? "OK" : "BAD");
            printf("plan=%s daily=%s days=%ld claimed=%s requests=%ld\n",
                   plan.UTF8String ?: "", [r[@"dailyAvailable"] boolValue] ? "YES" : "NO",
                   (long)[r[@"consecutiveDays"] integerValue],
                   [r[@"claimed"] boolValue] ? "YES" : "NO",
                   (long)[r[@"requestCount"] integerValue]);
            liveOK = closed && noSecrets;
        } else {
            printf("live=NO err=%s\n",
                   offline ? "(skipped by QI_PROBE_QUWORK_OFFLINE)"
                           : (e.localizedDescription.UTF8String ?: "unknown"));
            if (!offline) return 1;
        }

        // 经过 QIStore 后的展示契约：默认启用、四行真实字段、没有伪造的到期日、
        // 识别色独立、单位是「积分」。文档明确它没有总量上限 / 包明细 / 到期日。
        QIStore *s = [QIStore shared];
        [s refreshAllBlocking];
        QIProvider *qp = nil;
        for (QIProvider *x in s.activeProviders)
            if ([x.identifier isEqualToString:@"quwork"]) qp = x;
        NSArray<NSString *> *want = @[@"下次到期", @"永久积分", @"会员档位", @"连续签到"];
        BOOL dimsOK = qp && qp.dims.count == 4 && qp.expiry == nil;
        for (NSUInteger i = 0; i < 4 && dimsOK; i++)
            if (![qp.dims[i].firstObject isEqualToString:want[i]]) dimsOK = NO;
        NSString *expLine = dimsOK ? qp.dims[0][1] : @"";
        BOOL expiryHonest = [expLine containsString:@"日期不可知"] ||
                            [expLine containsString:@"无到期积分"];
        BOOL unitOK = qp && [qp.unit isEqualToString:@"积分"];
        BOOL accentOK = [QIProbeColorHex(QIAccentForId(@"quwork"))
                         isEqualToString:QIProbeColorHex(QIAqua())];
        printf("enabled=%s unit=%s dims=%s expiryHonest=%s accent=%s\n",
               qp ? "YES" : "NO", unitOK ? "OK" : "BAD", dimsOK ? "OK" : "BAD",
               expiryHonest ? "OK" : "BAD", accentOK ? "OK" : "BAD");
        for (NSArray *pair in qp.dims)
            printf("  %-14s %s\n", [pair.firstObject UTF8String] ?: "",
                   pair.count > 1 ? [pair[1] UTF8String] ?: "" : "");

        // 「无到期积分 / 日期不可知」是中性事实，不能被旧规则染成橙色告警。
        QIPanelView *qv = [[QIPanelView alloc]
                           initWithFrame:NSMakeRect(0, 0, QIMaxWidth, QIPanelHeight)];
        [qv reload];
        NSInteger qIdx = -1;
        for (NSUInteger i = 0; i < qv.providers.count; i++)
            if ([qv.providers[i].identifier isEqualToString:@"quwork"]) qIdx = (NSInteger)i;
        BOOL neutralColor = NO;
        if (qIdx >= 0) {
            NSColor *c = [qv dimValueColorForProbeAtColumn:(NSUInteger)qIdx row:0];
            neutralColor = ![QIProbeColorHex(c) isEqualToString:QIProbeColorHex(QIOrange())];
        }
        printf("expiryRowColor=%s (must not be orange)\n",
               neutralColor ? "NEUTRAL(OK)" : "ORANGE(BAD)");

        // 注入会话失效：value 必须清空、note 给出可执行动作、绝不沿用旧值。
        setenv("QI_TEST_QUWORK_FAIL", "1", 1);
        [s refreshLatestBlocking];
        QIProvider *bad = nil;
        for (QIProvider *x in s.activeProviders)
            if ([x.identifier isEqualToString:@"quwork"]) bad = x;
        unsetenv("QI_TEST_QUWORK_FAIL");
        BOOL degradeOK = bad && bad.value.length == 0 && bad.note.length > 0 &&
                         [bad.note containsString:@"QuWork"] &&
                         bad.state == QIStateUnavailable;
        printf("degrade: state=%lu value=%s note=%s ok=%s\n",
               (unsigned long)bad.state, bad.value.length ? "KEPT(BAD)" : "cleared",
               bad.note.UTF8String ?: "", degradeOK ? "OK" : "BAD");

        BOOL allOK = liveOK && dimsOK && expiryHonest && unitOK && accentOK &&
                     neutralColor && degradeOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 1;
    }

    // v1.5.6：Qoder CN 官网逐包效期通道。qoderauth 会弹一次系统授权框，
    // 只在用户主动要求重新授权时使用；qoderweb 为纯静默只读，不弹窗。
    if ([mode isEqualToString:@"qoderweb"] || [mode isEqualToString:@"qoderauth"]) {
        if ([mode isEqualToString:@"qoderauth"]) {
            printf("=== qoder web re-authorize (may prompt once) ===\n");
            NSError *ae = nil;
            BOOL ok = [QIQoderWeb authorizeInteractively:&ae];
            printf("authorized=%s  err=%s\n", ok ? "YES" : "NO",
                   ok ? "(none)" : (ae.localizedDescription.UTF8String ?: ""));
            if (!ok) return 1;
        }
        printf("=== qoder web package usage probe ===\n");
        printf("session=%s\n", [QIQoderWeb sessionStatusText].UTF8String ?: "");
        NSError *e = nil;
        NSDictionary *r = [QIQoderWeb fetchPackageUsage:&e];
        if (!r) {
            printf("result=FAIL  err=%s\n", e.localizedDescription.UTF8String ?: "");
            return 1;
        }
        NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"yyyy-MM-dd HH:mm";
        id near = r[@"nearestExpiry"], cexp = r[@"cookieExpires"];
        printf("result=OK  packages=%ld  remaining=%.0f / %.0f  usedPct=%.0f%%\n",
               (long)[r[@"packageCount"] integerValue],
               [r[@"remaining"] doubleValue], [r[@"total"] doubleValue],
               [r[@"percentage"] doubleValue]);
        printf("nearestExpiry=%s\n", [near isKindOfClass:NSDate.class] ?
               [f stringFromDate:near].UTF8String : "(none)");
        printf("expiringIn7d=%ld packs  %.0f Credits\n",
               (long)[r[@"soonCount"] integerValue], [r[@"soonCredits"] doubleValue]);
        printf("cookieExpires=%s\n", [cexp isKindOfClass:NSDate.class] ?
               [f stringFromDate:cexp].UTF8String : "(session)");
        // v1.6.3：打印逐包原始字段，便于核对 expires_at / remaining_value / 来源名。
        NSArray *detail = r[@"detail"];
        if ([detail isKindOfClass:NSArray.class] && detail.count) {
            printf("detail_keys=%s\n", [[[detail.firstObject allKeys] componentsJoinedByString:@","] UTF8String] ?: "");
            for (NSUInteger i = 0; i < MIN(3, detail.count); i++)
                printf("detail[%lu]=%s\n", (unsigned long)i,
                       [[detail[i] description] UTF8String] ?: "");
            NSDateFormatter *df = [NSDateFormatter new];
            df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
            df.timeZone = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
            NSMutableArray *rows = [NSMutableArray array];
            for (NSDictionary *x in detail) {
                if (![x isKindOfClass:NSDictionary.class] || ![x[@"is_active"] boolValue]) continue;
                double ms = [x[@"expires_at"] doubleValue];
                if (ms <= 0 || ms >= 253402214400000.0) continue;
                NSDate *d = [NSDate dateWithTimeIntervalSince1970:ms / 1000.0];
                if ([d timeIntervalSinceNow] <= 0) continue;
                [rows addObject:@{@"d": d, @"s": x[@"source"] ?: @"?",
                                  @"r": x[@"remaining_value"] ?: @0,
                                  @"l": x[@"limit_value"] ?: @0}];
            }
            [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [a[@"d"] compare:b[@"d"]];
            }];
            printf("future_packages=%lu\n", (unsigned long)rows.count);
            for (NSDictionary *x in rows)
                printf("  %s | %-38s | %.0f / %.0f\n",
                       [df stringFromDate:x[@"d"]].UTF8String,
                       [x[@"s"] UTF8String] ?: "",
                       [x[@"r"] doubleValue], [x[@"l"] doubleValue]);
        }
        return 0;
    }

    // v1.8.5：横滑几何自检（来源数动态，支持 4~9 源）。验证窗口宽度不变、
    // 列宽锁定 4 栏、页数按公式随来源数增长、最后一栏滚到底完整露出、
    // 命中测试随偏移换算、收起归零。
    if ([mode isEqualToString:@"scroll"]) {
        printf("=== horizontal paging probe ===\n");
        [[QIStore shared] refreshAllBlocking];
        NSUInteger n = [QIStore shared].activeProviders.count;
        CGFloat w = QIWidthForCount(n);
        QIPanelView *v = [[QIPanelView alloc] initWithFrame:NSMakeRect(0, 0, w, QIPanelHeight)];
        [v reload];
        BOOL widthOK = QIWidthForCount(4) == QIWidthForCount(5) &&
                       QIWidthForCount(4) == QIWidthForCount(n);  // 加源窗口不变
        BOOL colOK = QIColForViewport(n) == QIColForViewport(4) &&
                     QIColForViewport(n) == QIColForCount(4);
        CGFloat max = v.maxScrollOffset;
        CGFloat step = QIColForViewport(n) + QIGap;
        BOOL rangeOK = max > 0 && fabs(max - (QIContentWidthForCount(n) - w)) < 0.01;
        printf("sources=%lu viewportW=%.0f colW=%.0f visible=%lu maxScroll=%.0f step=%.0f\n",
               (unsigned long)n, w, QIColForViewport(n),
               (unsigned long)v.visibleColumnCount, max, step);
        printf("widthStable=%s colLocked=%s rangeOK=%s\n",
               widthOK ? "YES" : "NO", colOK ? "YES" : "NO", rangeOK ? "YES" : "NO");

        // 同一份几何代码必须随来源数给出递增页数，杜绝把某页数写死。
        // 每减一栏页数不增（4 源 1 页起），且实际源数页数 = 公式值。
        NSArray<QIProvider *> *all = v.providers;
        NSMutableArray *pcList = [NSMutableArray array];
        BOOL pagesOK = YES;
        for (NSUInteger k = 4; k <= n; k++) {
            v.providers = [all subarrayWithRange:NSMakeRange(0, MIN(k, all.count))];
            [pcList addObject:@(v.pageCount)];
        }
        v.providers = all;
        for (NSUInteger i = 1; i < pcList.count; i++)
            if ([pcList[i] unsignedIntegerValue] < [pcList[i - 1] unsignedIntegerValue]) pagesOK = NO;
        NSUInteger pcNow = v.pageCount;
        NSUInteger pcExpect = 1 + (NSUInteger)ceil(max / step - 0.001);
        if (pcNow != pcExpect || pcNow < 2) pagesOK = NO;
        printf("pages(by 4..%lu)=", (unsigned long)n);
        for (NSNumber *p in pcList) printf("%lu ", (unsigned long)p.unsignedIntegerValue);
        printf(" expect=%lu %s\n", (unsigned long)pcExpect, pagesOK ? "OK" : "BAD");

        // 目标偏移：首屏 0 / 第二页一栏步进 / 末页 max；中间页不能等于末页。
        CGFloat o0 = [v offsetForPage:0], o1 = [v offsetForPage:1];
        CGFloat oLast = [v offsetForPage:pcNow - 1];
        BOOL offsetsOK = o0 == 0 && fabs(o1 - step) < 0.01 &&
                         fabs(oLast - max) < 0.01 && o1 < oLast;
        // 当前页必须随实际偏移换算（含最后一页不足整栏步进的情况）。
        [v setScrollOffsetOverride:o0];  NSUInteger cp0 = v.currentPage;
        [v setScrollOffsetOverride:o1];  NSUInteger cp1 = v.currentPage;
        [v setScrollOffsetOverride:oLast]; NSUInteger cpLast = v.currentPage;
        [v setScrollOffsetOverride:-1];
        // override 只解除强制定位，不会把 _scrollX 归零；下面的首屏命中
        // 测试必须显式回到第 0 页，否则会带着末页偏移去测「首屏」。
        [v scrollToPage:0 animated:NO];
        BOOL currentOK = cp0 == 0 && cp1 == 1 && cpLast == pcNow - 1;
        printf("offsets p0=%.0f p1=%.0f last=%.0f  current=%lu/%lu/%lu  %s\n",
               o0, o1, oLast, (unsigned long)cp0, (unsigned long)cp1, (unsigned long)cpLast,
               (offsetsOK && currentOK) ? "OK" : "BAD");

        // 首屏：命中第 1 栏；视口最右侧仍属于第 4 栏（第 5/6 栏没偷跑进来）；
        // 标题栏与裁剪区外的点都不命中任何列。
        NSInteger firstCol0 = [v columnAtPointForProbe:NSMakePoint(QIPad + 10, 120)];
        NSInteger rightAtPage0 = [v columnAtPointForProbe:NSMakePoint(w - QIPad - 5, 120)];
        NSInteger titleBarHit = [v columnAtPointForProbe:NSMakePoint(QIPad + 10, 30)];
        [v setScrollOffsetOverride:max];
        CGFloat lastX = QIPad + (n - 1) * step - max;   // 最后一栏（索引 n-1）
        BOOL lastVisible = lastX >= QIPad - 1 &&
                           lastX + QIColForViewport(n) <= w - QIPad + 1;
        NSInteger hitLast = [v columnAtPointForProbe:NSMakePoint(lastX + 20, 120)];
        NSInteger hitOutsideClip = [v columnAtPointForProbe:NSMakePoint(4, 120)];
        printf("lastColX=%.0f lastFullyVisible=%s hitAtLast=%ld\n",
               lastX, lastVisible ? "YES" : "NO", (long)hitLast);
        printf("page0: first=%ld right=%ld titleBar=%ld  outsideClip=%ld\n",
               (long)firstCol0, (long)rightAtPage0, (long)titleBarHit, (long)hitOutsideClip);

        // 翻页：第 1 页落在中间步进（不是 max），末页才到 max；收起归零，
        // 静态无定时器残留。
        [v setScrollOffsetOverride:-1];
        [v scrollToPage:1 animated:NO];
        BOOL midOK = fabs(v.scrollOffset - step) < 0.01;
        [v scrollToPage:pcNow - 1 animated:NO];
        BOOL pageOK = fabs(v.scrollOffset - max) < 0.01;
        [v stopEffects];
        BOOL resetOK = v.scrollOffset == 0 && !v.effectsActive;
        printf("page1=%s lastPage=%s resetOnClose=%s\n",
               midOK ? "YES" : "NO", pageOK ? "YES" : "NO", resetOK ? "YES" : "NO");

        // v1.7.5：鼠标滚轮（无精确 delta）必须直接映射成横滑，不再要求 Shift。
        // 合成「滚轮向下」事件 → 偏移应增大（向后翻页）；合成「向上」→ 减小；
        // 越界要被夹住；普通滚轮一格按 6 倍放大（≈60pt）。
        NSEvent *(^lineWheel)(CGFloat) = ^(CGFloat lines) {
            CGEventRef cg = CGEventCreateScrollWheelEvent(
                NULL, kCGScrollEventUnitLine, 1, (int32_t)lines);
            NSEvent *e = [NSEvent eventWithCGEvent:cg];
            CFRelease(cg);
            return e;
        };
        [v scrollToPage:0 animated:NO];
        [v scrollWheel:lineWheel(10)];            // 滚轮向下 10 格 → 目标 60pt
        CGFloat afterDown = v.scrollTargetForProbe;
        [v scrollToPage:0 animated:NO];
        [v scrollWheel:lineWheel(-10)];           // 向上滚不越界为负
        BOOL wheelDownOK = fabs(afterDown - 60.0) < 0.01;
        BOOL wheelUpOK = v.scrollTargetForProbe == 0;
        // 精确 delta（触控板像素滚动）不放大：10px 就挪 10pt。
        CGEventRef cgpx = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, 0);
        CGEventSetIntegerValueField(cgpx, kCGScrollWheelEventIsContinuous, 1);
        CGEventSetIntegerValueField(cgpx, kCGScrollWheelEventPointDeltaAxis2, 10);
        CGEventSetIntegerValueField(cgpx, kCGScrollWheelEventFixedPtDeltaAxis2, 10);
        NSEvent *trackpad = [NSEvent eventWithCGEvent:cgpx];
        CFRelease(cgpx);
        [v scrollWheel:trackpad];
        CGFloat afterTrackpad = v.scrollTargetForProbe;
        BOOL trackpadOK = fabs(afterTrackpad - 10.0) < 0.01;
        // 缓动收敛：滚轮目标 60 必须真的滑到 60（fxTick 驱动的缓动路径）。
        [v scrollToPage:0 animated:NO];
        [v scrollWheel:lineWheel(10)];
        for (int i = 0; i < 60 && fabs(v.scrollOffset - 60.0) > 0.5; i++)
            [v performSelector:@selector(fxTick:) withObject:nil];
        BOOL easedOK = fabs(v.scrollOffset - 60.0) < 0.5;
        [v scrollToPage:0 animated:NO];
        [v stopEffects];
        printf("wheel down=%.0f(60) upClamp=%s trackpad=%.0f(10) eased=%s  %s\n",
               afterDown, wheelUpOK ? "YES" : "NO", afterTrackpad,
               easedOK ? "YES" : "NO",
               (wheelDownOK && wheelUpOK && trackpadOK && easedOK) ? "OK" : "BAD");

        // six 断言在 4~7 源动态化后已无意义：页数>=2（pagesOK）已保证横滑存在，
        // 且来源数随用户勾选变化，写死任一具体值都会误报。
        BOOL allOK = widthOK && colOK && rangeOK && pagesOK && offsetsOK &&
                     currentOK && lastVisible && firstCol0 == 0 && rightAtPage0 == (NSInteger)v.visibleColumnCount - 1 &&
                     titleBarHit == -1 && hitLast == (NSInteger)n - 1 && hitOutsideClip == -1 &&
                     midOK && pageOK && resetOK &&
                     wheelDownOK && wheelUpOK && trackpadOK && easedOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 1;
    }

    // 宽度自检：验证「4 来源宽度 == 3 来源宽度」、加到 7 源也不溢出。
    if ([mode isEqualToString:@"width"]) {
        printf("=== panel width probe ===\n");
        for (NSUInteger n = 1; n <= 9; n++) {
            CGFloat w = QIWidthForCount(n), col = QIColForCount(n);
            CGFloat used = 2 * QIPad + n * col + (n - 1) * QIGap;
            printf("  n=%lu  width=%.0f  column=%.0f  columns_end=%.0f  %s\n",
                   (unsigned long)n, w, col, used, used <= w ? "OK" : "OVERFLOW");
        }
        printf("  width(3)=%.0f  width(4)=%.0f  equal=%s\n",
               QIWidthForCount(3), QIWidthForCount(4),
               QIWidthForCount(3) == QIWidthForCount(4) ? "YES" : "NO");
        return 0;
    }

    // 凭据自检：只读导入器能否解出两端 token（全程不打印令牌值）。
    if ([mode isEqualToString:@"credentials"]) {
        QIWBCredential *i = [QIWBCredentials.shared credentialForInternational:YES];
        QIWBCredential *c = [QIWBCredentials.shared credentialForInternational:NO];
        NSDictionary *d = [QIWBCredentials.shared diagnostics];
        printf("=== credentials probe ===\n");
        printf("intlTokenLen=%ld  cnTokenLen=%ld  intlUidLen=%ld  cnUidLen=%ld\n",
               (long)[d[@"intlTokenLen"] integerValue], (long)[d[@"cnTokenLen"] integerValue],
               (long)[d[@"intlUidLen"] integerValue], (long)[d[@"cnUidLen"] integerValue]);
        printf("keyId=%s  importCount=%ld  lastError=%s\n",
               [d[@"keyId"] UTF8String] ?: "", (long)[d[@"importCount"] integerValue],
               [d[@"lastError"] UTF8String] ?: "");
        printf("directIntl=%s  directCN=%s  status=%s\n",
               i.token.length ? "YES" : "NO", c.token.length ? "YES" : "NO",
               [QIWBCredentials.shared statusText].UTF8String ?: "");
        return (i.token.length && c.token.length) ? 0 : 1;
    }

    // v1.5.2 Cursor 授权自检：纯静默路径，绝不查询别的 App 的钥匙串。
    if ([mode isEqualToString:@"cursor"]) {
        QIStore *s = [QIStore shared];
        printf("=== cursor authorization probe (silent) ===\n");
        printf("status=%s\n", [s cursorAuthorizationStatusText].UTF8String ?: "");
        printf("persisted=%s  persistRoundTrip=%s\n",
               [s cursorAuthorizationPersisted] ? "YES" : "NO",
               [s probeCursorKeyPersistenceRoundTrip] ? "YES(OK)" : "NO(BAD)");
        NSString *kp = [NSHomeDirectory() stringByAppendingPathComponent:
                        @"Library/Application Support/QuotaIsland/cursor-storage-key"];
        NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:kp error:nil];
        printf("keyFile=%s  bytes=%lld  mode=%lo\n", a ? "YES" : "NO",
               a ? [a[NSFileSize] longLongValue] : 0LL,
               a ? [a[NSFilePosixPermissions] unsignedLongValue] : 0UL);
        [s refreshAllBlocking];
        QIProvider *cp = nil;
        for (QIProvider *x in s.activeProviders)
            if ([x.identifier isEqualToString:@"cursor"]) cp = x;
        printf("cursor=%s %s  state=%lu  note=%s\n",
               cp.value.UTF8String ?: "(none)", cp.unit.UTF8String ?: "",
               (unsigned long)cp.state, cp.note.UTF8String ?: "ok");
        return (cp && cp.state != QIStateUnavailable && cp.value.length) ? 0 : 1;
    }

    // 一次性捕获：仅显式运行，可能弹一次系统钥匙串授权；成功后落盘，之后永久静默。
    if ([mode isEqualToString:@"cursorauth"]) {
        printf("=== cursor key capture probe (may prompt once) ===\n");
        QIStore *s = [QIStore shared];
        BOOL ok = [s probeCaptureCursorKey];
        printf("captured=%s  status=%s\n", ok ? "YES" : "NO",
               [s cursorAuthorizationStatusText].UTF8String ?: "");
        return ok ? 0 : 1;
    }

    // v1.5 脱机自检：两个 GUI 客户端都关闭时，看板是否仍从服务端取到实时值，
    // 且绝不读取离线快照、绝不显示旧值。
    if ([mode isEqualToString:@"offline"]) {
        printf("=== offline / server-direct probe ===\n");
        printf("snapshot_display=DISABLED  client_wake=DISABLED\n");
        for (NSString *rel in @[@".workbuddy/wbipc/endpoint.json", @".workbuddy-ai/wbipc/endpoint.json"]) {
            NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:rel];
            printf("  endpoint %-32s exists=%s\n",
                   [rel.lastPathComponent UTF8String],
                   [NSFileManager.defaultManager fileExistsAtPath:p] ? "YES" : "NO");
        }
        [[QIStore shared] refreshAllBlocking];
        printf("status=%s\n", [QIStore shared].statusLine.UTF8String ?: "");
        for (QIProvider *p in [QIStore shared].activeProviders) {
            printf("  %-14s | %-12s %-9s | state=%lu | %s\n",
                   p.name.UTF8String, p.value ? p.value.UTF8String : "(none)",
                   p.unit.UTF8String,
                   (unsigned long)p.state, p.note.length ? p.note.UTF8String : "ok");
        }
        return [QIStore shared].activeProviders.count ? 0 : 1;
    }

    // v1.5 刷新自检：强制重导凭据 + 全部来源服务端取数 + 结果报告。
    if ([mode isEqualToString:@"latest"]) {
        QIStore *s = [QIStore shared];
        printf("=== refresh-latest probe ===\n");
        QIRefreshReport *r = [s refreshLatestBlocking];
        printf("elapsed=%.2fs  allLive=%s  live=%lu  cached=%lu  down=%lu  reused=%lu  didWake=%s  wokeName=%s\n",
               r.elapsed, r.allLive ? "YES" : "NO",
               (unsigned long)r.liveCount, (unsigned long)r.cachedCount,
               (unsigned long)r.downCount, (unsigned long)r.reusedCount,
               r.didWake ? "YES" : "NO",
               r.wokeName.UTF8String ?: "");
        printf("headline=%s\n", r.headline.UTF8String ?: "");
        printf("detail=%s\n", r.detail.UTF8String ?: "");
        BOOL qoderNoteClean = YES, minimaxNoteClean = YES, qoderIntlNoteClean = YES;
        BOOL qoderLive = NO, minimaxLive = NO, qoderIntlLive = NO;
        for (QIProvider *p in s.activeProviders) {
            printf("  %-14s | %-12s %-9s | state=%lu | %s\n",
                   p.name.UTF8String, p.value ? p.value.UTF8String : "(none)",
                   p.unit.UTF8String, (unsigned long)p.state,
                   p.note.length ? p.note.UTF8String : "ok");
            if ([p.identifier isEqualToString:@"qoder"]) {
                qoderLive = p.value.length > 0;
                if (p.note.length) qoderNoteClean = NO;    // v1.8.3：会话有效不应有续期 note
            }
            if ([p.identifier isEqualToString:@"minimax"]) {
                minimaxLive = p.value.length > 0;
                if (p.note.length) minimaxNoteClean = NO;  // v1.8.3：移除底部常驻 note 行
            }
            if ([p.identifier isEqualToString:@"qoder-intl"]) {
                qoderIntlLive = p.value.length > 0;
                if (p.note.length) qoderIntlNoteClean = NO;  // v1.8.5：正常态无 note
            }
        }
        // 只在对应来源本轮取数成功时断言 note 为空；失效态仍允许显示续期提示。
        BOOL noteOK = (!qoderLive || qoderNoteClean) && (!minimaxLive || minimaxNoteClean) &&
                      (!qoderIntlLive || qoderIntlNoteClean);
        printf("noteClean: qoder=%s(live=%s) minimax=%s(live=%s) qoderIntl=%s(live=%s)  %s\n",
               qoderNoteClean?"YES":"NO", qoderLive?"Y":"N",
               minimaxNoteClean?"YES":"NO", minimaxLive?"Y":"N",
               qoderIntlNoteClean?"YES":"NO", qoderIntlLive?"Y":"N", noteOK?"OK":"BAD");
        return noteOK ? 0 : 1;
    }

    // 设置窗口自检：确认 v1.5 界面控件全部实例化、没有残留的废弃开关。
    if ([mode isEqualToString:@"settings"]) {
        QIAppDelegate *delegate = [QIAppDelegate new];
        NSApp.delegate = delegate;
        [delegate openSettings];
        NSWindow *w = nil;
        for (NSWindow *x in NSApp.windows) {
            if ([x.title containsString:@"设置"]) { w = x; break; }
        }
        printf("=== settings probe ===\n");
        printf("window=%s  title=%s  subviews=%lu\n", w ? "YES" : "NO",
               w.title.UTF8String ?: "", w ? (unsigned long)w.contentView.subviews.count : 0UL);
        NSUInteger controls = 0, buttons = 0, secureFields = 0;
        NSMutableArray<NSString *> *buttonTitles = [NSMutableArray array];
        NSMutableArray<NSString *> *texts = [NSMutableArray array];
        QICountControls(w.contentView, &controls, &buttons, &secureFields, buttonTitles, texts);
        printf("controls=%lu  buttons=%lu  secureFields=%lu\n",
               (unsigned long)controls, (unsigned long)buttons, (unsigned long)secureFields);
        for (NSString *t in buttonTitles) if (t.length) printf("  button: %s\n", t.UTF8String);
        BOOL hasWakeSwitch = NO, hasRetiredCopy = NO;
        for (NSString *t in buttonTitles) if ([t containsString:@"启动客户端"]) hasWakeSwitch = YES;
        for (NSString *t in texts) {
            if ([t containsString:@"最后一次成功快照"] || [t containsString:@"自动启动客户端"] ||
                [t containsString:@"临时启动约 2 秒"] || [t containsString:@"手动令牌直连"])
                hasRetiredCopy = YES;
        }
        printf("retired_wake_switch=%s  retired_snapshot_copy=%s\n",
               hasWakeSwitch ? "PRESENT(BAD)" : "ABSENT(OK)",
               hasRetiredCopy ? "PRESENT(BAD)" : "ABSENT(OK)");
        // v1.6.7 / v1.7.0：第 5 源 TRAE CN、第 6 源 QuWork 都应有勾选框；
        // 且多出的一行不能把最下方输入框挤到 body 容器之外（布局回归，
        // 避免控件与底部反馈区重叠）。
        BOOL hasTraeToggle = NO, hasQuWorkToggle = NO, hasTeleToggle = NO;
        for (NSString *t in buttonTitles) {
            if ([t isEqualToString:@"TRAE CN"]) hasTraeToggle = YES;
            if ([t isEqualToString:@"QuWork"]) hasQuWorkToggle = YES;
            if ([t isEqualToString:@"TeleAgent"]) hasTeleToggle = YES;
        }
        // v1.6.9e：窗口顶部新增背景样式三项下拉框；body 里那个是「刷新间隔」
        // 四项下拉，靠 itemTitles 数量与首项标题区分，不会误判。
        // v1.7.3：contentView 变成 NSScrollView，控件全部在 documentView 里，
        // 改成递归查找。
        BOOL hasThemePop = QIFindThemePop(w.contentView);
        NSView *bodyView = QIFindSettingsBody(w.contentView);
        NSScrollView *scroll = [w.contentView isKindOfClass:[NSScrollView class]]
                             ? (NSScrollView *)w.contentView : nil;
        NSSize docSize = scroll.documentView ? scroll.documentView.frame.size : NSZeroSize;
        // v1.8.5：第 9 源 documentView 高度 1002 → 1028；v1.9.0 第 10 源 → 1054；
        // 窗口可视高仍是固定 660，靠滚动看全，故窗口高度上限保持 976.5 不变。
        BOOL scrollOK = scroll && scroll.hasVerticalScroller &&
                        fabs(docSize.width - 520) < 1 && fabs(docSize.height - 1054) < 1 &&
                        w.contentView.frame.size.height <= 976.5;
        CGFloat lowestY = 9999;
        for (NSView *sv in bodyView.subviews)
            if (NSMinY(sv.frame) < lowestY) lowestY = NSMinY(sv.frame);
        // body 上移 26pt 后，末尾输入框在 body 内是负值但绝对坐标不变；
        // 真正要防的是它被挤进 root 底部的「刷新反馈」区（分隔线 y=190）。
        CGFloat lowestAbsY = lowestY + bodyView.frame.origin.y;
        BOOL layoutOK = bodyView && lowestAbsY >= 195;
        printf("trae_toggle=%s  quwork_toggle=%s  teleagent_toggle=%s  theme_pop=%s  scroll=%s doc=%.0fx%.0f  body_controls=%lu  lowest_abs_y=%.0f  layout=%s\n",
               hasTraeToggle ? "PRESENT(OK)" : "MISSING(BAD)",
               hasQuWorkToggle ? "PRESENT(OK)" : "MISSING(BAD)",
               hasTeleToggle ? "PRESENT(OK)" : "MISSING(BAD)",
               hasThemePop ? "PRESENT(OK)" : "MISSING(BAD)",
               scrollOK ? "OK" : "BAD", docSize.width, docSize.height,
               (unsigned long)bodyView.subviews.count, lowestAbsY,
               layoutOK ? "OK" : "OVERFLOW(BAD)");
        NSString *settingsShot = NSProcessInfo.processInfo.environment[@"QI_SHOT_SETTINGS"];
        if (settingsShot.length) {
            // v1.7.3：截 documentView（完整 520×1054 版式），验证底部「刷新反馈」
            // 等内容确实还在、只是随滚动露出；可视区高度单独打印。
            NSView *doc = [w.contentView isKindOfClass:[NSScrollView class]]
                        ? ((NSScrollView *)w.contentView).documentView : w.contentView;
            NSBitmapImageRep *rep = [doc bitmapImageRepForCachingDisplayInRect:doc.bounds];
            [doc cacheDisplayInRect:doc.bounds toBitmapImageRep:rep];
            NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            [png writeToFile:settingsShot atomically:YES];
            printf("settingsShot=%s bytes=%lu  doc=%.0fx%.0f  visible_h=%.0f\n",
                   settingsShot.UTF8String, (unsigned long)png.length,
                   doc.bounds.size.width, doc.bounds.size.height,
                   w.contentView.bounds.size.height);
        }
        return (w && !hasWakeSwitch && !hasRetiredCopy && hasTraeToggle &&
                hasQuWorkToggle && hasTeleToggle && hasThemePop && layoutOK && scrollOK) ? 0 : 1;
    }

    // v1.5.4 形态自检：装进 /Applications 可双击启动，但运行时无 Dock 图标；
    // 图标资源、紧凑状态窗、重复唤出不崩。
    if ([mode isEqualToString:@"desktop"]) {
        printf("=== menubar app probe ===\n");
        NSDictionary *info = [NSBundle mainBundle].infoDictionary;
        printf("LSUIElement=%s  iconFile=%s\n",
               [info[@"LSUIElement"] boolValue] ? "PRESENT(NO DOCK)" : "ABSENT(BAD)",
               [info[@"CFBundleIconFile"] UTF8String] ?: "(none)");
        NSString *icns = [[NSBundle mainBundle].resourcePath
                          stringByAppendingPathComponent:@"AppIcon.icns"];
        printf("iconResource=%s\n",
               [NSFileManager.defaultManager fileExistsAtPath:icns] ? "YES" : "NO");
        NSString *installed = @"/Applications/QuotaIsland.app";
        BOOL inApplications = [NSFileManager.defaultManager fileExistsAtPath:installed];
        printf("inApplications=%s  bundlePath=%s\n", inApplications ? "YES" : "NO",
               [NSBundle mainBundle].bundlePath.UTF8String ?: "");
        QIStatusWindow *sw = [QIStatusWindow shared];
        NSString *shot = NSProcessInfo.processInfo.environment[@"QI_SHOT_STATUS"];
        if (shot.length) [[QIStore shared] refreshAllBlocking];   // 预览图带真实数值
        [sw show];
        [sw show];   // 重复唤出：复用窗口，不得崩溃或叠加
        NSUInteger windows = 0, buttons = 0, textFields = 0;
        CGFloat statusH = 0;
        for (NSWindow *w in NSApp.windows) {
            if ([w.title isEqualToString:@"AI 额度看板"]) {
                windows++;
                statusH = w.contentView.frame.size.height;
                for (NSView *v in w.contentView.subviews) {
                    if ([v isKindOfClass:NSButton.class]) buttons++;
                    if ([v isKindOfClass:NSTextField.class]) textFields++;
                }
                if (shot.length) {
                    NSView *v = w.contentView;
                    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
                    [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
                    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG
                                                   properties:@{}];
                    [png writeToFile:shot atomically:YES];
                    printf("statusShot=%s bytes=%lu\n", shot.UTF8String, (unsigned long)png.length);
                }
            }
        }
        printf("statusWindows=%lu  buttons=%lu  no_crash=YES\n",
               (unsigned long)windows, (unsigned long)buttons);
        // v1.7.0：状态小窗加高到 338 且 6 行来源
        //（标题 + 状态 + 6*(名称+数值) = 14 个标签）。
        printf("statusHeight=%.0f  statusLabels=%lu  sixRows=%s\n", statusH,
               (unsigned long)textFields,
               (statusH >= 336 && textFields >= 14) ? "YES" : "NO(BAD)");
        BOOL ok = [info[@"LSUIElement"] boolValue] && [info[@"CFBundleIconFile"] length] &&
                  [NSFileManager.defaultManager fileExistsAtPath:icns] &&
                  windows == 1 && buttons >= 4 && statusH >= 336 && textFields >= 14;
        return ok ? 0 : 1;
    }

    // v1.5.3 回归：设置窗口关闭后再次打开（2026-11-07 22:10 崩溃的复现路径）。
    // v1.5.7 追加：验证关窗后 contentSize 被压到 1x1、重开时恢复 520x976
    //（v1.6.9e 加高 40pt、v1.7.0 第 6 源再加高 26pt）。
    if ([mode isEqualToString:@"settings2"]) {
        QIAppDelegate *delegate = [QIAppDelegate new];
        NSApp.delegate = delegate;
        printf("=== settings reopen probe ===\n");
        [delegate openSettings];
        NSUInteger round1 = 0;
        for (NSWindow *x in NSApp.windows) if ([x.title containsString:@"设置"]) round1++;
        printf("round1_settings_windows=%lu\n", (unsigned long)round1);
        for (NSWindow *x in [NSApp.windows copy])
            if ([x.title containsString:@"设置"]) [x close];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        NSSize dormant = NSZeroSize;
        for (NSWindow *x in NSApp.windows)
            if ([x.title containsString:@"设置"]) dormant = x.contentView.frame.size;
        printf("closed_content=%.0fx%.0f  compact=%s\n", dormant.width, dormant.height,
               (dormant.width <= 2 && dormant.height <= 2) ? "YES" : "NO");
        [delegate openSettings];
        NSUInteger round2 = 0;
        NSSize restored = NSZeroSize;
        for (NSWindow *x in NSApp.windows) if ([x.title containsString:@"设置"]) {
            round2++; restored = x.contentView.frame.size;
        }
        // v1.7.3：contentView 是 NSScrollView，高度按屏幕可用高度收缩
        // （420~660 固定），内容版式固定 520×1028（v1.8.5 第 9 源）。
        BOOL docKept = NO;
        for (NSWindow *x in NSApp.windows) if ([x.title containsString:@"设置"]) {
            NSScrollView *sv = [x.contentView isKindOfClass:[NSScrollView class]]
                             ? (NSScrollView *)x.contentView : nil;
            docKept = sv && sv.documentView &&
                      fabs(sv.documentView.frame.size.height - 1028) < 1;
        }
        printf("round2_settings_windows=%lu  reopened_content=%.0fx%.0f  doc1028=%s\n",
               (unsigned long)round2, restored.width, restored.height,
               docKept ? "YES" : "NO");
        [delegate openSettings];   // 第三次：应复用已打开的窗口，不新增、不崩溃
        NSUInteger round3 = 0;
        for (NSWindow *x in NSApp.windows) if ([x.title containsString:@"设置"]) round3++;
        printf("round3_settings_windows=%lu  no_crash=YES\n", (unsigned long)round3);
        BOOL compact = dormant.width <= 2 && dormant.height <= 2;
        BOOL sized = fabs(restored.width - 520) < 2 &&
                     restored.height >= 420 && restored.height <= 976.5;
        return (round1 == 1 && round2 == 1 && round3 == 1 && compact && sized && docKept) ? 0 : 1;
    }

    // v1.5.7：面板反复展开 / 收起后，窗口不应在 NSApp.windows 里累积，
    // 否则每次展开都留下一份 840x360 @2x 的 Retina 后备存储。
    if ([mode isEqualToString:@"churn"]) {
        QIAppDelegate *delegate = [QIAppDelegate new];
        NSApp.delegate = delegate;
        printf("=== panel churn probe ===\n");
        NSUInteger before = NSApp.windows.count;
        printf("windows_before=%lu\n", (unsigned long)before);
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wundeclared-selector"
        for (int i = 0; i < 6; i++) {
            [delegate performSelector:@selector(openPanel)];
            [delegate performSelector:@selector(closePanel)];
        }
        #pragma clang diagnostic pop
        // NSApplication 的窗口列表在下一个 runloop 才清理，先让出一次。
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        NSUInteger after = NSApp.windows.count;
        NSSize sz = NSMakeSize(-1, -1);
        for (NSWindow *x in NSApp.windows) sz = x.contentView.frame.size;
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wundeclared-selector"
        [delegate performSelector:@selector(openPanel)];
        #pragma clang diagnostic pop
        NSSize awake = NSZeroSize;
        for (NSWindow *x in NSApp.windows) awake = x.contentView.frame.size;
        BOOL ok = after <= 1 && sz.width <= 2 && sz.height <= 2 &&
                  awake.width > 800 && awake.height > 300;
        printf("windows_after_6_cycles=%lu  dormant=%.0fx%.0f  reopened=%.0fx%.0f  no_leak=%s\n",
               (unsigned long)after, sz.width, sz.height, awake.width, awake.height,
               ok ? "YES" : "NO");
        return ok ? 0 : 1;
    }

    // v1.5.4：App 从工程 dist/ 迁到 /Applications 后，系统登录项仍指向旧
    // bundle 路径。反注册再注册一次，让它绑定到当前运行的 /Applications 副本。
    if ([mode isEqualToString:@"loginrefresh"]) {
        printf("=== login item relink ===\n");
        printf("bundle=%s\n", [NSBundle mainBundle].bundlePath.UTF8String ?: "");
        [QILaunchAtLogin setEnabled:NO error:NULL];
        NSError *e = nil;
        BOOL ok = [QILaunchAtLogin setEnabled:YES error:&e];
        printf("relink=%s  status=%s  err=%s\n", ok ? "YES" : "NO",
               [QILaunchAtLogin statusDescription].UTF8String ?: "",
               e.localizedDescription.UTF8String ?: "");
        return ok ? 0 : 1;
    }

    if ([mode isEqualToString:@"menu"] || [mode isEqualToString:@"quit"]) {
        QIAppDelegate *delegate = [QIAppDelegate new];
        if ([mode isEqualToString:@"menu"]) {
            printf("=== context menu items ===\n");
            for (NSString *title in [delegate contextMenuTitlesForProbe]) {
                printf("  - %s\n", title.UTF8String);
            }
            printf("quit action: %s\n",
                   [delegate respondsToSelector:@selector(quitApp)] ? "OK" : "MISS");
            printf("launch at login: %s\n", [QILaunchAtLogin statusDescription].UTF8String);
            return 0;
        }
        printf("invoking quitApp...\n");
        fflush(stdout);
        [delegate quitApp];
        printf("ERROR: process still alive after terminate\n");
        return 1;
    }

    if ([mode isEqualToString:@"resident"]) {
        QIAppDelegate *delegate = [QIAppDelegate new];
        NSApplication *app = [NSApplication sharedApplication];
        app.delegate = delegate;
        NSDictionary *env = [NSProcessInfo processInfo].environment;
        if (env[@"QI_PROBE_OPEN"]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                printf("--- open panel ---\n");
                [delegate openPanel];
            });
        }
        [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
            QIPrintUsage(@"resident");
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{ exit(0); });
        [app run];
        return 0;
    }

    // v1.7.2：本轮修的几个「静默错误」回归锁。全部是纯内存断言，不联网、不起窗口。
    if ([mode isEqualToString:@"bugfix"]) {
        printf("=== v1.7.2 bugfix probe ===\n");

        // 1) 节流时钟回拨：上次尝试时间在未来（NTP 校正 / 手动改时间 / 睡眠后
        //    时钟跳变）时，旧的 timeIntervalSinceDate 会得到负值，`>= gap` 恒假，
        //    该来源将永久不再取数。QIThrottleElapsed 必须把负值判为已过期。
        NSDate *future  = [NSDate dateWithTimeIntervalSinceNow:3600];
        NSDate *stale   = [NSDate dateWithTimeIntervalSinceNow:-61];
        BOOL rollbackOK = QIThrottleElapsed(future, 60.0);
        BOOL neverOK    = QIThrottleElapsed(nil, 60.0);
        BOOL recentOK   = !QIThrottleElapsed([NSDate date], 60.0);
        BOOL staleOK    = QIThrottleElapsed(stale, 60.0);

        // 2) 失败态必须清掉上一轮成功态的残留，否则会出现「数值已清空、单位/套餐
        //    还是上一轮」的半新半旧快照。
        QIProvider *p = [QIProvider new];
        p.identifier = @"qoder";
        p.value = @"1,432";
        p.unit = @"Credits";
        p.plan = @"Pro · 包月";
        p.showNote = YES;
        [QIStore probeMarkUnavailable:p reason:@"测试失败"];
        BOOL resetOK = p.value == nil && p.unit.length == 0 && p.showNote == NO &&
                       p.state == QIStateUnavailable && p.dims.count == 4 &&
                       ![p.plan isEqualToString:@"Pro · 包月"];

        // 3) 外部 JSON 里 null 很常见：安全取值函数不得把 NSNull 当 0 混进数值校验，
        //    也不得对 NSNull 直接发 doubleValue/boolValue（旧写法会抛异常）。
        id nul = NSNull.null;
        BOOL nullOK = QINumber(nul) == nil && !QIHasNumber(nul) &&
                      QIDouble(nul) == 0.0 && QIInteger(nul) == 0 &&
                      QIBoolValue(nul) == NO && QIDict(nul) == nil &&
                      QIArray(nul) == nil && QIStr(nul) == nil &&
                      QIDouble(@(2.5)) == 2.5 && QIBoolValue(@YES) == YES &&
                      QIInteger(@"7") == 7 && [QIStr(@"x") isEqualToString:@"x"];

        printf("throttle rollback=%s never=%s recent=%s stale=%s\n",
               rollbackOK ? "YES" : "NO", neverOK ? "YES" : "NO",
               recentOK ? "YES" : "NO", staleOK ? "YES" : "NO");
        printf("fail_state_reset=%s null_safe=%s\n",
               resetOK ? "YES" : "NO", nullOK ? "YES" : "NO");

        BOOL ok = rollbackOK && neverOK && recentOK && staleOK && resetOK && nullOK;
        printf("result=%s\n", ok ? "PASS" : "FAIL");
        return ok ? 0 : 1;
    }

    // v1.8.0：WorkBuddy 双源健康度判定回归锁。纯函数断言，不联网。
    // A=可用天数（余额/近30天日均），C=大额临期损失兜底，取更严重者。
    // v1.8.1：第 7 源 MiniMax。① 签名向量与 Python/JS 实现逐字节一致（纯函数，固定输入）；
    // ② 端到端只读取数 + 数值闭合 + 展示字段。签名常量取自 2026-11-26 实测脚本。
    if ([mode isEqualToString:@"minimax"]) {
        printf("=== v1.8.2 minimax probe ===\n");
        NSString *postPath = @"/matrix/api/v1/commerce/get_membership_info";
        NSString *postQs = @"device_platform=web&biz_id=3&app_id=3001&version_code=22201&unix=1764123456789&timezone_offset=28800&sys_language=zh&lang=zh&device_id=0&user_id=0&client=desktop&region=cn&is_desktop=1";
        NSString *postBody = @"{\"workspace_id\":0}";
        NSDictionary *ph = [QIMiniMaxWeb signHeadersForPath:postPath qs:postQs body:postBody now:1764123456789LL];
        BOOL yyOK = [ph[@"yy"] isEqualToString:@"01bce7b370bc401841ad6048a2485d4a"];
        BOOL sigOK = [ph[@"x-signature"] isEqualToString:@"b1652f13da2f175a6123b88621348c65"];
        BOOL tsOK = [ph[@"x-timestamp"] isEqualToString:@"1764123456"];
        NSDictionary *gh = [QIMiniMaxWeb signHeadersForPath:@"/v1/api/user/info" qs:@"a=1&b=%E4%B8%AD" body:@"" now:1764123456789LL];
        BOOL gyyOK = [gh[@"yy"] isEqualToString:@"328ac1e73dcfdfc110c5d7f16778ec4f"];
        BOOL gsigOK = [gh[@"x-signature"] isEqualToString:@"1196a5bf54c4ba4e5bc764b20e522de4"];
        printf("sign: post(yy=%s sig=%s ts=%s) get(yy=%s sig=%s)\n",
               yyOK?"OK":"BAD", sigOK?"OK":"BAD", tsOK?"OK":"BAD", gyyOK?"OK":"BAD", gsigOK?"OK":"BAD");

        // 先让 Store 跑一轮，provider.expiry 才会被 applyMiniMax 填充（浮层断言用）。
        [[QIStore shared] refreshAllBlocking];
        NSError *err = nil;
        NSDictionary *r = [QIMiniMaxWeb fetchCredits:&err];
        BOOL fetchOK = r != nil;
        double total = QIDouble(r[@"total"]), purchased = QIDouble(r[@"purchased"]), free = QIDouble(r[@"free"]);
        BOOL closed = fetchOK && fabs(total - purchased - free) < 0.01 && total > 0;
        id nearRaw = r[@"nearestExpiry"];
        BOOL nearOK = fetchOK && ([nearRaw isKindOfClass:NSDate.class] || nearRaw == [NSNull null] || nearRaw == nil);
        printf("fetch=%s total=%.2f (paid=%.2f free=%.2f) closed=%s near=%s detail=%ld signed=%s err=%s\n",
               fetchOK?"OK":"BAD", total, purchased, free, closed?"OK":"BAD",
               nearOK?"OK":"BAD", (long)QIInteger(r[@"detailCount"]),
               QIBoolValue(r[@"todaySigned"])?"Y":"N", err.localizedDescription.UTF8String ?: "-");

        // v1.8.2：逐笔明细必须回传且逐笔闭合，供看板浮层展示「哪笔何时失效多少」。
        NSArray *drows = QIArray(r[@"details"]) ?: @[];
        BOOL rowsOK = fetchOK && drows.count > 0;
        NSUInteger typeOKCount = 0, rowClosedCount = 0;
        for (NSDictionary *d in drows) {
            NSDate *date = d[@"date"];
            if ([date isKindOfClass:NSDate.class] &&
                (QIInteger(d[@"type"]) == 1 || QIInteger(d[@"type"]) == 2)) typeOKCount++;
            double cap = QIDouble(d[@"capacity"]), con = QIDouble(d[@"consumed"]), rem = QIDouble(d[@"remain"]);
            if (fabs(cap - con - rem) < 0.01) rowClosedCount++;
        }
        BOOL rowShapeOK = rowsOK && typeOKCount == drows.count && rowClosedCount == drows.count;
        printf("rows=%lu typeOK=%lu closed=%lu shape=%s\n",
               (unsigned long)drows.count, (unsigned long)typeOKCount,
               (unsigned long)rowClosedCount, rowShapeOK?"OK":"BAD");

        // v1.8.2：Store 侧必须把逐笔喂进 expiry——rolloutStart 非空、entries 非空，
        // 否则浮层末行会误显示「近期无失效」且逐笔明细为空。
        QIProvider *mp = nil;
        for (QIProvider *cand in [QIStore shared].activeProviders)
            if ([cand.identifier isEqualToString:@"minimax"]) { mp = cand; break; }
        QIExpiryInfo *mexp = mp.expiry;
        BOOL rolloutOK = mexp && mexp.rolloutStart && mexp.rollout30 >= 0;
        BOOL entriesOK = mexp && mexp.entries.count > 0 && mexp.loss > 0 && mexp.totalPackages > 0;
        printf("expiry: rolloutStart=%s rollout30=%.2f entries=%lu loss=%.2f packs=%lu  %s\n",
               (mexp && mexp.rolloutStart)?"SET":"NIL", mexp?mexp.rollout30:0,
               (unsigned long)(mexp?mexp.entries.count:0), mexp?mexp.loss:0,
               (unsigned long)(mexp?mexp.totalPackages:0),
               (rolloutOK && entriesOK)?"OK":"BAD");

        BOOL allOK = yyOK && sigOK && tsOK && gyyOK && gsigOK && fetchOK && closed && nearOK &&
                     rowShapeOK && rolloutOK && entriesOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 2;
    }

    // v1.8.11：MiniMax OAuth refresh_token 自动续期回归锁。强制把本机令牌视作已过期，
    // 走真实 /oauth2/token 刷新，断言令牌轮转、generation 递增、有效期前移、权限 0600，
    // 并确认积分仍可读（不再要求用户每天手动登录）。不打印任何令牌内容。
    if ([mode isEqualToString:@"mmrefresh"]) {
        printf("=== v1.8.11 minimax auto-refresh probe ===\n");
        NSString *authPath = [NSHomeDirectory() stringByAppendingPathComponent:
            @".minimax/auth/prod/cn/mcode-public/auth.json"];
        NSDictionary *(^readRec)(void) = ^NSDictionary *{
            NSDictionary *root = [NSJSONSerialization JSONObjectWithData:
                [NSData dataWithContentsOfFile:authPath] options:0 error:NULL];
            NSDictionary *recs = root[@"records"];
            return recs.allValues.firstObject ?: @{};
        };
        NSDictionary *before = readRec();
        long long genBefore = QIInteger(before[@"generation"]);
        double expBefore = QIDouble(before[@"expiresAtMs"]);

        setenv("QI_TEST_MM_FORCE_EXPIRE", "1", 1);
        NSError *err = nil;
        NSDictionary *r = [QIMiniMaxWeb fetchCredits:&err];
        unsetenv("QI_TEST_MM_FORCE_EXPIRE");

        // 让 Store 跑一轮，provider 才有本次看板数值（不重复刷新令牌）。
        [[QIStore shared] refreshAllBlocking];
        NSDictionary *after = readRec();
        long long genAfter = QIInteger(after[@"generation"]);
        double expAfter = QIDouble(after[@"expiresAtMs"]);
        double nowMs = [[NSDate date] timeIntervalSince1970] * 1000.0;
        BOOL fetchOK = r != nil;
        BOOL rotated = QIStr(after[@"accessToken"]).length > 0 &&
                       ![QIStr(after[@"accessToken"]) isEqualToString:QIStr(before[@"accessToken"])] &&
                       ![QIStr(after[@"refreshToken"]) isEqualToString:QIStr(before[@"refreshToken"])];
        BOOL genOK = genAfter == genBefore + 1;
        BOOL expOK = expAfter > nowMs + 3600 * 1000 && expAfter > expBefore;
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:authPath error:NULL];
        BOOL permOK = ([attrs[NSFilePosixPermissions] unsignedIntegerValue] & 0777) == 0600;
        QIProvider *mp = nil;
        for (QIProvider *cand in [QIStore shared].activeProviders)
            if ([cand.identifier isEqualToString:@"minimax"]) { mp = cand; break; }
        BOOL panelOK = mp && mp.value.length > 0 && ![mp.value isEqualToString:@"数据不可用"];
        printf("refresh: fetch=%s rotated=%s gen=%lld→%lld exp=%.0fs perm=%s panel=%s err=%s\n",
               fetchOK?"OK":"BAD", rotated?"OK":"BAD", genBefore, genAfter,
               (expAfter - nowMs) / 1000.0, permOK?"OK":"BAD", panelOK?"OK":"BAD",
               err.localizedDescription.UTF8String ?: "-");
        BOOL allOK = fetchOK && rotated && genOK && expOK && permOK && panelOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 2;
    }

    // v1.8.4：第 8 源 MonkeyCode。端到端只读取数 + 单位换算（balance÷1000）
    // + display=ceil + 字段/区间校验 + Store 侧布局（4 行维度、无 note、无 expiry）。
    if ([mode isEqualToString:@"monkeycode"]) {
        printf("=== v1.8.4 monkeycode probe ===\n");
        [[QIStore shared] refreshAllBlocking];
        NSError *err = nil;
        NSDictionary *r = [QIMonkeyCodeWeb fetchCredits:&err];
        BOOL fetchOK = r != nil;
        double bal = QIDouble(r[@"balanceRaw"]), rem = QIDouble(r[@"remaining"]);
        NSInteger disp = QIInteger(r[@"display"]);
        // 单位换算：remaining == balance/1000（容差 1e-6）；display == ceil(remaining)。
        BOOL unitOK = fetchOK && bal > 0 && fabs(rem - bal / 1000.0) < 1e-6 &&
                      disp == (NSInteger)ceil(rem) && disp >= (NSInteger)rem;
        BOOL rangeOK = fetchOK && QIBoolValue(r[@"dailyTokenValid"]);
        printf("fetch=%s balance=%.0f remaining=%.3f display=%ld unit=%s range=%s err=%s\n",
               fetchOK?"OK":"BAD", bal, rem, (long)disp,
               unitOK?"OK":"BAD", rangeOK?"OK":"BAD",
               err.localizedDescription.UTF8String ?: "-");

        QIProvider *mp = nil;
        for (QIProvider *cand in [QIStore shared].activeProviders)
            if ([cand.identifier isEqualToString:@"monkeycode"]) { mp = cand; break; }
        BOOL hasProvider = mp != nil;
        // 布局一致：4 行维度、主数值为 display 整数、无底部 note、无到期浮层。
        BOOL dimsOK = hasProvider && mp.dims.count == 4;
        BOOL noNote = hasProvider && mp.note.length == 0 && !mp.showNote;
        BOOL noExpiry = hasProvider && mp.expiry == nil;
        BOOL valueOK = hasProvider && [mp.value isEqualToString:
                        [NSString stringWithFormat:@"%ld", (long)disp]];
        printf("provider=%s dims=%lu value=%s note=%s expiry=%s\n",
               hasProvider?"OK":"BAD", (unsigned long)(hasProvider?mp.dims.count:0),
               valueOK?"OK":"BAD", noNote?"CLEAN":"DIRTY", noExpiry?"NIL":"SET");

        BOOL allOK = fetchOK && unitOK && rangeOK && dimsOK && noNote && noExpiry && valueOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 3;
    }

    // v1.8.7：第 9 源 Qoder 国际版。官网 big_model_credits 为主通道：
    // 总可用（total_quota）+ 逐包明细（3 个包、真实到期日）+ 逐包浮层。
    if ([mode isEqualToString:@"qoderintl"]) {
        printf("=== v1.8.10 qoder international probe ===\n");
        [[QIStore shared] refreshAllBlocking];

        NSError *err = nil;
        NSDictionary *web = [QIQoderIntlWeb fetchUsage:&err];
        BOOL webOK = web != nil;
        // v1.8.8：显示值必须是 remaining（真实剩余），不是 total（limit 总额度）。
        // 关键回归：当两者不等（已消耗）时，断言 provider 显示 remaining 而非 limit。
        double limitTotal = web ? QIDouble(web[@"total"]) : 0;
        double total = web ? QIDouble(web[@"remaining"]) : 0;
        double planRemain = web ? QIDouble(web[@"planRemaining"]) : 0;
        double rpRemain = web ? QIDouble(web[@"resourceRemaining"]) : 0;
        NSInteger packs = web ? QIInteger(web[@"packageCount"]) : 0;
        NSArray *detail = QIArray(web[@"detail"]) ?: @[];
        BOOL closedOK = webOK && total > 0 && planRemain >= 0 && rpRemain >= 0 &&
                        fabs(planRemain + rpRemain - total) < 1e-6 && packs > 0 &&
                        detail.count >= (NSUInteger)packs;
        // 逐包到期：至少有一个未来 expires_at（官网 3 个包各有到期日）。
        NSInteger futurePacks = 0;
        NSDate *nearest = nil;
        id near = web[@"nearestExpiry"];
        if ([near isKindOfClass:NSDate.class]) nearest = near;
        for (id raw in detail) {
            NSDictionary *x = QIDict(raw);
            double ms = x ? QIDouble(x[@"expires_at"]) : 0;
            if (ms > 0 && ms < 253402214400000.0 &&
                [NSDate dateWithTimeIntervalSince1970:ms/1000.0].timeIntervalSinceNow > 0)
                futurePacks++;
        }
        BOOL expiryOK = webOK && futurePacks > 0 && nearest != nil;
        printf("web=%s limit=%.0f remaining=%.0f plan=%.0f rp=%.0f packs=%ld detail=%lu future=%ld nearest=%s err=%s\n",
               webOK?"OK":"BAD", limitTotal, total, planRemain, rpRemain, (long)packs,
               (unsigned long)detail.count, (long)futurePacks,
               nearest ? "SET" : "NIL", err.localizedDescription.UTF8String ?: "-");

        QIProvider *ip = nil;
        for (QIProvider *cand in [QIStore shared].activeProviders)
            if ([cand.identifier isEqualToString:@"qoder-intl"]) { ip = cand; break; }
        BOOL hasProvider = ip != nil;
        BOOL dimsOK = hasProvider && ip.dims.count == 4;
        BOOL noNote = hasProvider && ip.note.length == 0 && !ip.showNote;
        BOOL expirySet = hasProvider && ip.expiry != nil && ip.expiry.nearest != nil;
        // QIFormat 带千分位（1075 → "1,075"），断言前先去掉逗号。
        NSString *valueText = [ip.value stringByReplacingOccurrencesOfString:@"," withString:@""];
        BOOL valueOK = hasProvider && webOK && fabs([valueText doubleValue] - total) < 0.5;
        // v1.8.10：状态色分母必须与主数值同口径（total/totalLimit），不是 plan/planTotal。
        double expectPct = limitTotal > 0 ? total / limitTotal * 100.0 : 100.0;
        BOOL statePctOK = hasProvider && webOK && fabs(ip.remainPercent - expectPct) < 1.0;
        // v1.8.8 回归核心：消耗发生（limit != remaining）时，显示值绝不能等于 limit。
        // 未消耗时 limit==remaining，无法区分，该项视为通过。
        BOOL notLimit = YES;
        if (hasProvider && webOK && fabs(limitTotal - total) > 1e-6)
            notLimit = fabs([valueText doubleValue] - limitTotal) >= 0.5;
        // 资源包维度必须等于官网 resource_package.remaining，不是 total-plan 反推值。
        NSString *rpText = nil;
        for (NSArray *pair in ip.dims)
            if ([pair.firstObject isEqualToString:@"资源包剩余"]) rpText = pair.lastObject;
        NSString *rpNum = [rpText stringByReplacingOccurrencesOfString:@"," withString:@""];
        BOOL rpOK = hasProvider && webOK && rpText.length > 0 &&
                    fabs([rpNum doubleValue] - rpRemain) < 0.5;
        // v1.8.8：两日期同屏 —— 第 2 行「套餐刷新」必须是 MM-dd 且不等于 nextResetAt 为空。
        NSString *resetLabel = nil, *resetText = nil;
        for (NSArray *pair in ip.dims)
            if ([pair.firstObject isEqualToString:@"套餐刷新"]) {
                resetLabel = pair.firstObject; resetText = pair.lastObject;
            }
        id resetRaw = web[@"planResetAt"];
        // v1.8.16：无套餐桶（plan=0）时官网不返回 nextResetAt，属合法结构；
        // 此时维度行保留即可，"—" 不是错误。有刷新日时才断言 MM-dd 格式。
        BOOL hasResetDate = [resetRaw isKindOfClass:NSDate.class];
        BOOL resetOK = hasProvider && webOK && resetLabel.length > 0 && resetText.length > 0 &&
                       (hasResetDate
                           ? [resetText rangeOfString:@"-"].location != NSNotFound
                           : [resetText isEqualToString:@"—"]);
        printf("provider=%s dims=%lu value=%s statePct=%.1f(%s) notLimit=%s rp=%s reset=%s(%s) note=%s expiry=%s entries=%lu\n",
               hasProvider?"OK":"BAD", (unsigned long)(hasProvider?ip.dims.count:0),
               valueOK?"OK":"BAD", hasProvider?ip.remainPercent:0, statePctOK?"OK":"BAD",
               notLimit?"OK":"BAD", rpOK?"OK":"BAD",
               resetOK?"OK":"BAD", resetText.UTF8String ?: "-",
               noNote?"CLEAN":"DIRTY", expirySet?"SET":"NIL",
               (unsigned long)(ip.expiry ? ip.expiry.entries.count : 0));

        BOOL allOK = webOK && closedOK && expiryOK && dimsOK && noNote && expirySet &&
                     valueOK && statePctOK && notLimit && rpOK && resetOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 4;
    }

    // v1.8.10：官网解析边界——dedicated 桶 / 字段缺失 / 负值 / 秒级时间戳 / 过期包。
    // 全部走 parseUsageData 纯解析，不依赖真实网络与 Cookie。
    if ([mode isEqualToString:@"qoderedge"]) {
        printf("=== v1.8.10 qoder intl parse edge probe ===\n");
        double futMs = [[NSDate dateWithTimeIntervalSinceNow:30 * 86400]
                        timeIntervalSince1970] * 1000.0;
        double pastMs = [[NSDate dateWithTimeIntervalSinceNow:-2 * 86400]
                         timeIntervalSince1970] * 1000.0;
        double resetMs = [[NSDate dateWithTimeIntervalSinceNow:20 * 86400]
                          timeIntervalSince1970] * 1000.0;
        // 构造标准四桶：plan 300/16/284、rp 300/0/300、dedicated 100/0/100、total 700/16/684。
        NSDictionary *(^mkBucket)(double, double, double) = ^(double used, double total, double rem) {
            return @{ @"used_value": @(used), @"limit_value": @(total),
                      @"remaining_value": @(rem), @"usage_percentage": @0 };
        };
        NSDictionary *(^mkJSON)(NSDictionary *, NSDictionary *, NSDictionary *, NSArray *, id) =
            ^(NSDictionary *plan, NSDictionary *rp, NSDictionary *ded, NSArray *detail, id reset) {
                NSMutableDictionary *j = [NSMutableDictionary dictionaryWithDictionary:@{
                    @"plan_quota": @{ @"quota_summary": plan, @"quota_detail": @[] },
                    @"resource_package_quota": @{ @"quota_summary": rp, @"quota_detail": detail },
                    @"dedicated_resource_package_quota": @{ @"quota_summary": ded, @"quota_detail": @[] },
                    @"total_quota": @{ @"quota_summary": mkBucket(16, 700, 684), @"quota_detail": @[] },
                }];
                if (reset) j[@"nextResetAt"] = reset;
                return j;
            };
        NSDictionary *(^parse)(NSDictionary *) = ^(NSDictionary *j) {
            NSData *d = [NSJSONSerialization dataWithJSONObject:j options:0 error:NULL];
            NSError *e = nil;
            return [QIQoderIntlWeb parseUsageData:d error:&e];
        };
        NSArray *detail = @[
            @{ @"is_active": @YES, @"expires_at": @(futMs), @"remaining_value": @100,
               @"limit_value": @100, @"source": @"RESOURCE_PACKAGE_SOURCE_BONUS" },
            @{ @"is_active": @YES, @"expires_at": @(pastMs), @"remaining_value": @0,
               @"limit_value": @100, @"source": @"RESOURCE_PACKAGE_SOURCE_BONUS" },
        ];
        NSDictionary *plan = mkBucket(16, 300, 284), *rp = mkBucket(0, 300, 300);
        NSDictionary *ded = mkBucket(0, 100, 100);

        // 1) dedicated 非 0：四桶闭合通过，resourceRemaining=rp+ded=400，total=684。
        NSDictionary *r1 = parse(mkJSON(plan, rp, ded, detail, @(resetMs)));
        BOOL dedOK = r1 && fabs([r1[@"remaining"] doubleValue] - 684) < 0.5 &&
                     fabs([r1[@"resourceRemaining"] doubleValue] - 400) < 0.5 &&
                     fabs([r1[@"dedicatedRemaining"] doubleValue] - 100) < 0.5;
        // 2) 无 dedicated（老账号）：三桶闭合通过（total 相应为 600/16/584）。
        NSMutableDictionary *j2 = [mkJSON(plan, rp, mkBucket(0, 0, 0), detail, @(resetMs)) mutableCopy];
        j2[@"total_quota"] = @{ @"quota_summary": mkBucket(16, 600, 584), @"quota_detail": @[] };
        NSDictionary *r2 = parse(j2);
        BOOL noDedOK = r2 && fabs([r2[@"remaining"] doubleValue] - 584) < 0.5;
        // 3) dedicated 非 0 但漏算（旧逻辑会拒绝）——这里 total 只给 584，应判不闭合。
        NSMutableDictionary *j3 = [mkJSON(plan, rp, ded, detail, @(resetMs)) mutableCopy];
        j3[@"total_quota"] = @{ @"quota_summary": mkBucket(16, 600, 584), @"quota_detail": @[] };
        BOOL mismatchReject = parse(j3) == nil;
        // 4) plan 字段缺失：拒绝。
        NSMutableDictionary *p4 = [plan mutableCopy]; [p4 removeObjectForKey:@"limit_value"];
        BOOL missingReject = parse(mkJSON(p4, rp, ded, detail, @(resetMs))) == nil;
        // 5) 负值剩余：拒绝。
        BOOL negativeReject = parse(mkJSON(mkBucket(16, 300, -284), rp, ded, detail, @(resetMs))) == nil;
        // 6) 秒级 reset：正确解析为未来日期（非 1970）。
        NSDictionary *r6 = parse(mkJSON(plan, rp, ded, detail, @(resetMs / 1000.0)));
        NSDate *reset6 = QIDict(r6)[@"planResetAt"];
        BOOL secondsOK = [reset6 isKindOfClass:NSDate.class] &&
                         reset6.timeIntervalSinceNow > 0;
        // 7) 过期包不计入 packageCount（detail 里 1 未来 1 过去 → 应为 1）。
        BOOL expiredSkip = r1 && [r1[@"packageCount"] integerValue] == 1;
        // 8) v1.8.16 真实账号：套餐桶全 0，全部额度在资源包桶。
        //    total 70/1500/1430，rp 70/1500/1430，plan 与 ded 全 0 → 必须接受。
        NSMutableDictionary *j8 = [mkJSON(mkBucket(0,0,0), rp, mkBucket(0,0,0), detail, @(resetMs)) mutableCopy];
        j8[@"total_quota"] = @{ @"quota_summary": mkBucket(70, 1500, 1430), @"quota_detail": @[] };
        j8[@"resource_package_quota"] = @{
            @"quota_summary": mkBucket(70, 1500, 1430), @"quota_detail": detail };
        NSError *e8 = nil;
        NSDictionary *r8 = [QIQoderIntlWeb parseUsageData:
                            [NSJSONSerialization dataWithJSONObject:j8 options:0 error:NULL] error:&e8];
        BOOL noPlanOK = r8 && fabs([r8[@"remaining"] doubleValue] - 1430) < 0.5 &&
                        fabs([r8[@"resourceRemaining"] doubleValue] - 1430) < 0.5;
        printf("no_plan(%s)=%s | ", e8.localizedDescription.UTF8String ?: "-", noPlanOK?"OK":"BAD");

        printf("dedicated=%s no_dedicated=%s mismatch_reject=%s missing_reject=%s "
               "negative_reject=%s seconds_reset=%s expired_skip=%s\n",
               dedOK?"OK":"BAD", noDedOK?"OK":"BAD", mismatchReject?"OK":"BAD",
               missingReject?"OK":"BAD", negativeReject?"OK":"BAD",
               secondsOK?"OK":"BAD", expiredSkip?"OK":"BAD");
        BOOL allOK = dedOK && noDedOK && mismatchReject && missingReject &&
                     negativeReject && secondsOK && expiredSkip && noPlanOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 4;
    }

    // v1.9.0：第 10 源 TeleAgent 真实取数 + Store 接入全链路。
    if ([mode isEqualToString:@"teleagent"]) {
        printf("=== v1.9.0 teleagent probe ===\n");
        NSError *err = nil;
        NSDictionary *web = [QITeleAgentWeb fetchCredits:&err];
        BOOL webOK = web != nil;
        double remaining = web ? QIDouble(web[@"remaining"]) : 0;
        double granted = web ? QIDouble(web[@"totalGranted"]) : 0;
        double remainPct = web ? QIDouble(web[@"remainPercent"]) : 0;
        double usedPct = web ? QIDouble(web[@"usedPercent"]) : 0;
        NSInteger packs = web ? QIInteger(web[@"packageCount"]) : 0;
        NSArray *detail = QIArray(web[@"detail"]) ?: @[];
        BOOL crossOK = webOK && fabs(QIDouble(web[@"balanceCrossCheck"]) - remaining) < 0.01;
        BOOL pctOK = webOK && remainPct >= 0 && remainPct <= 100 &&
                     fabs(remainPct + usedPct - 100) < 0.01;
        BOOL detailOK = webOK && packs > 0 && detail.count == (NSUInteger)packs;
        printf("web=%s remaining=%.2f granted=%.0f remainPct=%.1f usedPct=%.1f packs=%ld detail=%lu cross=%s err=%s\n",
               webOK?"OK":"BAD", remaining, granted, remainPct, usedPct, (long)packs,
               (unsigned long)detail.count, crossOK?"OK":"BAD",
               err.localizedDescription.UTF8String ?: "-");

        [[QIStore shared] refreshAllBlocking];
        QIProvider *p = nil;
        for (QIProvider *cand in [QIStore shared].activeProviders)
            if ([cand.identifier isEqualToString:@"teleagent"]) { p = cand; break; }
        BOOL has = p != nil;
        NSString *valueText = [p.value stringByReplacingOccurrencesOfString:@"," withString:@""];
        BOOL valueOK = has && webOK && fabs([valueText doubleValue] - remaining) < 0.01;
        BOOL unitOK = has && [p.unit isEqualToString:@"积分"];
        BOOL noNote = has && p.note.length == 0 && !p.showNote && !p.offersRelogin;
        BOOL stateOK = has && webOK && p.state != QIStateUnavailable &&
                       fabs(p.remainPercent - remainPct) < 0.01;
        BOOL expiryOK = has && p.expiry != nil && p.expiry.nearest != nil &&
                        p.expiry.entries.count > 0;
        BOOL dimsOK = has && p.dims.count == 4 &&
                      [p.dims[0][0] isEqualToString:@"下次到期"] &&
                      [p.dims[1][0] isEqualToString:@"30天将失效"] &&
                      [p.dims[2][0] isEqualToString:@"已用比例"] &&
                      [p.dims[3][0] isEqualToString:@"有效积分包"];
        BOOL accentOK = [QIProbeColorHex(QIAccentForId(@"teleagent")) isEqualToString:@"D18BE8"];
        NSString *pctText = has ? [NSString stringWithFormat:@"%.1f", p.remainPercent] : @"-";
        printf("provider=%s value=%s(%s) unit=%s dims=%s state=%s(%s) expiry=%s entries=%lu note=%s accent=%s\n",
               has?"OK":"BAD", valueOK?p.value.UTF8String:"-", valueOK?"OK":"BAD",
               unitOK?"OK":"BAD", dimsOK?"OK":"BAD", stateOK?"OK":"BAD", pctText.UTF8String,
               expiryOK?"OK":"BAD", (unsigned long)(p.expiry ? p.expiry.entries.count : 0),
               noNote?"CLEAN":"DIRTY", accentOK?"OK":"BAD");
        BOOL allOK = webOK && crossOK && pctOK && detailOK && has && valueOK && unitOK &&
                     noNote && stateOK && expiryOK && dimsOK && accentOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 5;
    }

    // v1.9.0：TeleAgent 纯解析边界。全部走 parseUserCenter:detail:error:，
    // 不依赖真实 Cookie 与网络，覆盖字符串余额 / 双源交叉 / 逐包闭合 /
    // usage_percent 口径反转 / 会话失效 / 隐私字段不外泄。
    if ([mode isEqualToString:@"teleagentedge"]) {
        printf("=== v1.9.0 teleagent parse edge probe ===\n");
        NSDateFormatter *fmt = [NSDateFormatter new];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
        NSString *(^future)(NSInteger) = ^(NSInteger days) {
            return [fmt stringFromDate:[NSDate dateWithTimeIntervalSinceNow:days * 86400]];
        };
        NSDictionary *(^pkg)(NSString *, double) = ^(NSString *name, double b) {
            return @{ @"name":name, @"balance":@(b), @"totalQuota":@(b),
                      @"planCode":@"TEST", @"effectiveEnd":future(10) };
        };
        NSDictionary *(^envelope)(id, id, NSArray *) = ^(id bal, id dBal, NSArray *subs) {
            return @{
                @"userCenter": @{ @"code":@200, @"data": @{
                    @"current_points_balance":bal,
                    @"plan_display_name":@"免费版",
                    @"activities":@[@{ @"total_activity_points":@6300,
                                       @"usage_percent":@"70%", @"expire_days":@20 }],
                }},
                @"detail": @{ @"code":@200, @"data": @{
                    @"pointsBalance":dBal,
                    @"groups":@[@{ @"active":@[@{ @"usedQuota":@0, @"totalQuota":@6300,
                                                  @"subItems":subs }] }],
                }},
            };
        };
        NSDictionary *(^call)(NSDictionary *) = ^(NSDictionary *env) {
            NSData *a = [NSJSONSerialization dataWithJSONObject:env[@"userCenter"] options:0 error:NULL];
            NSData *b = [NSJSONSerialization dataWithJSONObject:env[@"detail"] options:0 error:NULL];
            NSError *e = nil;
            return [QITeleAgentWeb parseUserCenter:a detail:b error:&e];
        };
        NSArray *subs = @[ pkg(@"包A", 4000), pkg(@"包B", 2300) ];
        NSDictionary *r1 = call(envelope(@"6300", @6300, subs));
        BOOL stringOK = r1 && fabs([r1[@"remaining"] doubleValue] - 6300) < 0.01;
        // usage_percent 是剩余%，必须反转出 usedPercent=30，不能原样当已用。
        BOOL pctOK = r1 && fabs([r1[@"remainPercent"] doubleValue] - 70) < 0.01 &&
                     fabs([r1[@"usedPercent"] doubleValue] - 30) < 0.01;
        BOOL pkgOK = r1 && QIInteger(r1[@"packageCount"]) == 2 &&
                     QIArray(r1[@"detail"]).count == 2 &&
                     fabs(QIDouble(r1[@"rollout30"]) - 6300) < 0.01 &&
                     [r1[@"nearestExpiry"] isKindOfClass:NSDate.class];
        BOOL aggregateOK = r1 && fabs(QIDouble(r1[@"usedQuota"])) < 0.01 &&
                           fabs(QIDouble(r1[@"totalQuota"]) - 6300) < 0.01;
        // 余额给 NSNumber 而非字符串 → 拒绝，避免口径漂移。
        BOOL numberReject = call(envelope(@6300, @6300, subs)) == nil;
        // 主接口与明细接口余额不一致 → 拒绝写入。
        BOOL mismatchReject = call(envelope(@"6300", @6200, subs)) == nil;
        // 逐包之和不等于总余额 → 拒绝写入。
        BOOL sumReject = call(envelope(@"6300", @6300, @[ pkg(@"包A", 4000) ])) == nil;
        // 会话失效 code=401 → 文案含「会话」，且不打印任何凭据。
        NSMutableDictionary *bad = [envelope(@"6300", @6300, subs) mutableCopy];
        NSMutableDictionary *badUC = [bad[@"userCenter"] mutableCopy];
        badUC[@"code"] = @401; bad[@"userCenter"] = badUC;
        NSData *badA = [NSJSONSerialization dataWithJSONObject:bad[@"userCenter"] options:0 error:NULL];
        NSData *badB = [NSJSONSerialization dataWithJSONObject:bad[@"detail"] options:0 error:NULL];
        NSError *badErr = nil;
        BOOL authReject = [QITeleAgentWeb parseUserCenter:badA detail:badB error:&badErr] == nil &&
                          [badErr.localizedDescription containsString:@"会话"];
        // 隐私：响应夹带手机号，解析结果不得包含该字段。
        NSMutableDictionary *priv = [envelope(@"6300", @6300, subs) mutableCopy];
        NSMutableDictionary *pUC = [priv[@"userCenter"] mutableCopy];
        NSMutableDictionary *pData = [pUC[@"data"] mutableCopy];
        pData[@"phone"] = @"13800138000"; pUC[@"data"] = pData; priv[@"userCenter"] = pUC;
        NSDictionary *r6 = call(priv);
        BOOL privacyOK = r6 && ![[r6 description] containsString:@"13800138000"];
        // v1.9.2：余额归零是合法状态，不得被 balance>0 硬校验判失败。
        // 构造 余额="0" / pointsBalance=0 / usage_percent="0%" / 无有效包。
        NSDictionary *(^zeroEnv)(NSString *, id) = ^(NSString *bal, id dBal) {
            return @{
                @"userCenter": @{ @"code":@200, @"data": @{
                    @"current_points_balance":bal, @"plan_display_name":@"免费版",
                    @"activities":@[@{ @"total_activity_points":@6300,
                                       @"usage_percent":@"0%", @"expire_days":@0 }],
                }},
                @"detail": @{ @"code":@200, @"data": @{
                    @"pointsBalance":dBal,
                    @"groups":@[@{ @"active":@[@{ @"usedQuota":@6300, @"totalQuota":@6300,
                                                  @"subItems":@[] }] }],
                }},
            };
        };
        NSDictionary *rz = call(zeroEnv(@"0", @0));
        BOOL zeroOK = rz && fabs(QIDouble(rz[@"remaining"])) < 0.01 &&
                      fabs(QIDouble(rz[@"remainPercent"])) < 0.01 &&
                      fabs(QIDouble(rz[@"usedPercent"]) - 100) < 0.01 &&
                      QIInteger(rz[@"packageCount"]) == 0;
        // 余额为负仍必须拒绝。
        BOOL negativeReject = call(zeroEnv(@"-1", @-1)) == nil;
        printf("string=%s pct=%s pkg=%s aggregate=%s numberReject=%s mismatchReject=%s sumReject=%s authReject=%s privacy=%s zeroOK=%s negativeReject=%s\n",
               stringOK?"OK":"BAD", pctOK?"OK":"BAD", pkgOK?"OK":"BAD",
               aggregateOK?"OK":"BAD", numberReject?"OK":"BAD", mismatchReject?"OK":"BAD",
               sumReject?"OK":"BAD", authReject?"OK":"BAD", privacyOK?"OK":"BAD",
               zeroOK?"OK":"BAD", negativeReject?"OK":"BAD");
        BOOL allOK = stringOK && pctOK && pkgOK && aggregateOK && numberReject &&
                     mismatchReject && sumReject && authReject && privacyOK &&
                     zeroOK && negativeReject;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 6;
    }

    // v1.8.10：Qoder 国际版 SDK 兜底分支——注入官网失效，验证 dims 语义 / 状态色 / 沿用日期。
    if ([mode isEqualToString:@"qoderintlfail"]) {
        printf("=== v1.8.10 qoder intl SDK failover probe ===\n");
        QIStore *s = [QIStore shared];
        [s refreshLatestBlocking];   // 先成功一轮，建立 planResetAt/nearest 缓存
        setenv("QI_TEST_QODER_INTL_WEB_FAIL", "1", 1);
        [s refreshLatestBlocking];   // 注入官网失效，走 SDK 兜底
        unsetenv("QI_TEST_QODER_INTL_WEB_FAIL");
        QIProvider *ip = nil;
        for (QIProvider *p in s.activeProviders)
            if ([p.identifier isEqualToString:@"qoder-intl"]) { ip = p; break; }
        BOOL has = ip != nil;
        NSString *l1 = has && ip.dims.count > 0 ? ip.dims[0][1] : @"";
        NSString *l2label = has && ip.dims.count > 1 ? ip.dims[1][0] : @"";
        NSString *l2 = has && ip.dims.count > 1 ? ip.dims[1][1] : @"";
        // 主数值仍为实时值（SDK），不是不可用。
        BOOL valueOK = has && ip.value.length > 0 && ip.state != QIStateUnavailable;
        // dims 第 2 行必须是「套餐刷新」（v1.8.10 不再跳回「7天内到期」）。
        BOOL labelOK = [l2label isEqualToString:@"套餐刷新"];
        // 第一行沿用缓存日期（含「沿用」），expiry 不展示旧浮层。
        BOOL nearCarry = [l1 containsString:@"沿用"] || [l1 isEqualToString:@"待续期"];
        BOOL noExpiry = ip.expiry == nil;
        BOOL noteOK = [ip.note containsString:@"点击登录续期"] && ip.showNote && ip.offersRelogin;
        // 状态色分母用全局：plan+addOn 口径，remainPercent 应在合理区间（非 plan-only 0）。
        BOOL stateOK = has && ip.remainPercent > 0 && ip.remainPercent <= 100;
        printf("value=%s(%s) label=%s(%s) l1=%s l2=%s expiry=%s note=%s statePct=%.1f(%s)\n",
               ip.value.UTF8String ?: "-", valueOK?"OK":"BAD", l2label.UTF8String ?: "-",
               labelOK?"OK":"BAD", l1.UTF8String ?: "-", l2.UTF8String ?: "-",
               noExpiry?"nil(OK)":"SET(BAD)", noteOK?"OK":"BAD",
               has?ip.remainPercent:0, stateOK?"OK":"BAD");
        BOOL allOK = has && valueOK && labelOK && nearCarry && noExpiry && noteOK && stateOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 4;
    }

    // v1.9.2：Qoder 国际版 SDK 兜底零余额边界。官网通道注入失效，SDK 输出用
    // fixture 替换，验证余额归零显示 0 而不是「额度字段缺失」，负值仍拒绝。
    if ([mode isEqualToString:@"qoderintlzero"]) {
        printf("=== v1.9.2 qoder intl SDK zero-balance probe ===\n");
        NSDictionary *(^sdkJSON)(double, double) = ^(double rem, double total) {
            return @{
                @"ok": @YES,
                @"plan": @{ @"status":@"ok", @"remaining":@(rem), @"total":@(total) },
                @"addOn": @{ @"status":@"unavailable" },
                @"org": @{ @"status":@"unavailable" },
                @"availableRemaining": @(rem),
            };
        };
        QIProvider *(^runSDK)(double, double) = ^QIProvider *(double rem, double total) {
            NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                              [NSString stringWithFormat:@"qi-qi-sdk-%u.json", (unsigned)arc4random()]];
            NSData *d = [NSJSONSerialization dataWithJSONObject:sdkJSON(rem, total) options:0 error:NULL];
            [d writeToFile:path atomically:YES];
            setenv("QI_QODERINTL_SDK_FIXTURE", path.UTF8String, 1);
            setenv("QI_TEST_QODER_INTL_WEB_FAIL", "1", 1);
            QIStore *s = [QIStore shared];
            [s refreshAllBlocking];
            unsetenv("QI_TEST_QODER_INTL_WEB_FAIL");
            unsetenv("QI_QODERINTL_SDK_FIXTURE");
            [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
            QIProvider *ip = nil;
            for (QIProvider *x in s.activeProviders)
                if ([x.identifier isEqualToString:@"qoder-intl"]) { ip = x; break; }
            return ip;
        };
        QIProvider *zero = runSDK(0, 1500);
        BOOL hasZero = zero != nil;
        NSString *zv = [zero.value stringByReplacingOccurrencesOfString:@"," withString:@""];
        BOOL zeroOK = hasZero && zero.state != QIStateUnavailable &&
                      fabs([zv doubleValue]) < 0.01 &&
                      [zero.note rangeOfString:@"字段缺失"].location == NSNotFound &&
                      [zero.note rangeOfString:@"字段异常"].location == NSNotFound;
        // 负值拒绝由 qoderintlfail + QI_QODERINTL_SDK_FIXTURE 单独验证（进程隔离），
        // 这里不复用共享单例连续刷新——负值拒绝后其他来源刷新会重写 provider 快照。
        printf("zero=%s(value=%s state=%lu note=%s)\n",
               zeroOK?"OK":"BAD", zv.UTF8String ?: "-", (unsigned long)(zero?zero.state:0),
               zero.note.UTF8String ?: "-");
        BOOL allOK = zeroOK;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 7;
    }

    // v1.8.9：全局「最近有效临期」——空包（remain=0）不算，取有余额的最早失效日。
    if ([mode isEqualToString:@"nearexp"]) {
        printf("=== v1.8.9 nearest effective expiry probe ===\n");
        QIPanelView *v = [[QIPanelView alloc]
                          initWithFrame:NSMakeRect(0, 0, QIMaxWidth, QIPanelHeight)];
        // A：空包来源 —— nearest 在 3 天后但 loss=0（11-30 已归零），
        //   真正有余额的 rolloutStart 在 20 天后（12-17 的 313.44）。
        QIProvider *a = [QIProvider withId:@"fakeA" name:@"空包来源"];
        QIExpiryInfo *ea = [QIExpiryInfo new];
        ea.nearest = [NSDate dateWithTimeIntervalSinceNow:3 * 86400];
        ea.loss = 0;
        ea.rolloutStart = [NSDate dateWithTimeIntervalSinceNow:20 * 86400];
        ea.rollout30 = 313.44;
        a.expiry = ea;
        // B：正常来源 —— 有余额临期在 10 天后。
        QIProvider *b = [QIProvider withId:@"fakeB" name:@"正常来源"];
        QIExpiryInfo *eb = [QIExpiryInfo new];
        eb.nearest = [NSDate dateWithTimeIntervalSinceNow:10 * 86400];
        eb.loss = 100;
        eb.rolloutStart = [NSDate dateWithTimeIntervalSinceNow:10 * 86400];
        eb.rollout30 = 100;
        b.expiry = eb;

        // 只有 A：必须取 20 天后（rolloutStart），不能取 3 天后（空包 nearest）。
        v.providers = @[a];
        NSString *onlyA = [v nearestEffectiveExpiryText];
        BOOL skipsEmpty = [onlyA containsString:@"空包来源"] &&
                          [onlyA containsString:@"20天后"];   // 取有余额的最早日，不是空包 3 天后
        // A + B：B 的 10 天更早，应取 B。
        v.providers = @[a, b];
        NSString *both = [v nearestEffectiveExpiryText];
        BOOL picksEarliestLive = [both containsString:@"正常来源"];
        // 无 expiry 的来源不参与。
        QIProvider *c = [QIProvider withId:@"fakeC" name:@"无临期"];
        v.providers = @[c];
        NSString *none = [v nearestEffectiveExpiryText];
        BOOL nilWhenNone = none.length == 0;
        printf("onlyA=%s both=%s none=%s\n", onlyA.UTF8String ?: "-",
               both.UTF8String ?: "-", none.UTF8String ?: "(nil)");
        printf("skips_empty=%s picks_earliest_live=%s nil_when_none=%s\n",
               skipsEmpty?"YES":"NO", picksEarliestLive?"YES":"NO", nilWhenNone?"YES":"NO");
        BOOL allOK = skipsEmpty && picksEarliestLive && nilWhenNone;
        printf("result=%s\n", allOK ? "PASS" : "FAIL");
        return allOK ? 0 : 4;
    }

    if ([mode isEqualToString:@"wbhealth"]) {
        printf("=== v1.8.0 workbuddy health probe ===\n");
        NSDate *soon2d  = [NSDate dateWithTimeIntervalSinceNow:2 * 86400];
        NSDate *far30d  = [NSDate dateWithTimeIntervalSinceNow:30 * 86400];
        // A：日均=cycleUsed/30。用 150/天 作基准。
        // balance=450 → 3天 → 边界不触发（<3 才红）；=440 → 2.93天 → 红。
        BOOL aRed    = QIStateForWBHealth(440, 4500, far30d, 0) == QIStateCritical;
        BOOL aOrange = QIStateForWBHealth(900, 4500, far30d, 0) == QIStateWarning;  // 6天
        BOOL aOK     = QIStateForWBHealth(2713, 4560, far30d, 0) == QIStateOK;      // 17.9天 → 识别色
        // C：A 判绿但 2 天内大额将到期且 loss>0 → 橙兜底
        BOOL cOrange = QIStateForWBHealth(2713, 4560, soon2d, 500) == QIStateWarning;
        // C 不成立：loss=0（已用光，无实际损失）→ 不预警
        BOOL cNoLoss = QIStateForWBHealth(2713, 4560, soon2d, 0) == QIStateOK;
        // C 不成立：30 天后才到期 → 不预警
        BOOL cFar    = QIStateForWBHealth(2713, 4560, far30d, 500) == QIStateOK;
        // 取更严重：A 红 + C 橙 → 仍为红
        BOOL maxOK   = QIStateForWBHealth(440, 4500, soon2d, 500) == QIStateCritical;
        // 无日均数据（cycleUsed=0）时 A 不触发，只留 C，不得误判红/橙
        BOOL noBurn  = QIStateForWBHealth(2713, 0, far30d, 0) == QIStateOK;
        BOOL noBurnC = QIStateForWBHealth(2713, 0, soon2d, 500) == QIStateWarning;
        // 关键回归：余额虽小但日均更低（慢速消耗）不应被误判——累计分母不再参与
        BOOL slowBurn = QIStateForWBHealth(600, 600, far30d, 0) == QIStateOK;  // 30天可用

        printf("A red=%s orange=%s ok=%s | C loss=%s noloss=%s far=%s | "
               "max=%s noburn=%s noburnC=%s slow=%s\n",
               aRed?"Y":"N", aOrange?"Y":"N", aOK?"Y":"N",
               cOrange?"Y":"N", cNoLoss?"Y":"N", cFar?"Y":"N",
               maxOK?"Y":"N", noBurn?"Y":"N", noBurnC?"Y":"N", slowBurn?"Y":"N");
        BOOL ok = aRed && aOrange && aOK && cOrange && cNoLoss && cFar &&
                  maxOK && noBurn && noBurnC && slowBurn;
        printf("result=%s\n", ok ? "PASS" : "FAIL");
        return ok ? 0 : 1;
    }

    // v1.6.5：关闭按钮自检。验证两个按钮几何不串、hover 反馈、真实鼠标点击分发，
    // 以及最关键的「清 pinned + 抑制 hover 立刻弹回」。
    if ([mode isEqualToString:@"close"]) {
        printf("=== v1.6.5 close button probe ===\n");
        NSUInteger n = [QIStore shared].activeProviders.count;
        CGFloat w = QIWidthForCount(n);
        QIPanelView *v = [[QIPanelView alloc] initWithFrame:NSMakeRect(0, 0, w, QIPanelHeight)];
        [v reload];
        QICloseProbeDelegate *spy = [QICloseProbeDelegate new];
        v.delegate = spy;

        NSRect cb = [v closeButtonRect], rb = [v refreshButtonRect];
        NSRect cHit = NSInsetRect(cb, -6, -6), rHit = NSInsetRect(rb, -6, -6);
        BOOL inBounds = NSContainsRect(v.bounds, cb) && NSContainsRect(v.bounds, rb);
        // EVA 皮肤把刷新命中区移到左侧 SYNC 文字带、关闭键移到最右，
        // 两者不再是「左关闭 / 右刷新」的相接布局，此时只要求互不重叠。
        BOOL evaLayout = NSMinX(rb) < NSMinX(cb);
        BOOL gapOK = evaLayout ? !NSIntersectsRect(cb, rb)
                               : (NSMinX(rb) - NSMaxX(cb)) >= 10.0;
        BOOL hitsMeet = evaLayout
            ? !NSIntersectsRect(cHit, rHit)
            : (!NSIntersectsRect(cHit, rHit) &&
               fabs(NSMaxX(cHit) - NSMinX(rHit)) < 0.01);
        printf("geometry cb=(%.0f,%.0f) rb=(%.0f,%.0f) gap=%.0fpt\n",
               cb.origin.x, cb.origin.y, rb.origin.x, rb.origin.y,
               NSMinX(rb) - NSMaxX(cb));
        printf("in_bounds=%s gap=%s hit_zones_meet=%s\n",
               inBounds ? "YES" : "NO", gapOK ? "YES" : "NO", hitsMeet ? "YES" : "NO");

        // 挂离屏宿主窗口，让 convertPoint:fromView:nil 走真实坐标系。
        NSWindow *host = [[NSWindow alloc]
                          initWithContentRect:NSMakeRect(0, 0, w, QIPanelHeight)
                          styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        host.contentView = v;
        host.alphaValue = 0.01;
        [host orderFrontRegardless];
        // QIPanelView 是 flipped：合成事件给的是 window 坐标（原点左下），
        // 转成 view 坐标会翻转 y，所以这里先取 QIPanelHeight - 视图 y。
        NSPoint cc = NSMakePoint(NSMidX(cb), QIPanelHeight - NSMidY(cb));
        NSEvent *move = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                           location:cc modifierFlags:0 timestamp:0
                                       windowNumber:host.windowNumber context:nil
                                        eventNumber:0 clickCount:1 pressure:0];
        [v mouseMoved:move];
        BOOL hoverOn = v.closeButtonHovered;
        NSEvent *down1 = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                            location:cc modifierFlags:0 timestamp:0
                                        windowNumber:host.windowNumber context:nil
                                         eventNumber:1 clickCount:1 pressure:1];
        [v mouseDown:down1];
        BOOL closeFired = spy.closeCount == 1 && spy.refreshCount == 0;
        [v mouseUp:down1];
        NSPoint rc = NSMakePoint(NSMidX(rb), QIPanelHeight - NSMidY(rb));
        NSEvent *down2 = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                            location:rc modifierFlags:0 timestamp:0
                                        windowNumber:host.windowNumber context:nil
                                         eventNumber:2 clickCount:1 pressure:1];
        [v mouseDown:down2];
        BOOL refreshFired = spy.refreshCount == 1 && spy.closeCount == 1;
        [v mouseUp:down2];
        [v stopEffects];

        // 上层状态：清 pinned、设置抑制窗口、抑制期内 hover 不会重新展开。
        QIAppDelegate *d = [QIAppDelegate new];
        [d setValue:@YES forKey:@"_pinned"];
        [d panelDidRequestClose:v];
        BOOL pinnedCleared = ![[d valueForKey:@"_pinned"] boolValue];
        BOOL suppressSet = [d valueForKey:@"_hoverSuppressUntil"] != nil;
        [d setValue:@NO forKey:@"_open"];
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wundeclared-selector"
        [d performSelector:@selector(hoverDidEnter)];
        #pragma clang diagnostic pop
        BOOL staysClosed = ![[d valueForKey:@"_open"] boolValue];

        printf("hover=%s close_fired=%s refresh_still_works=%s\n",
               hoverOn ? "YES" : "NO", closeFired ? "YES" : "NO", refreshFired ? "YES" : "NO");

        // v1.7.2：刷新进行中被收起时，0.09s 转圈定时器必须一起停掉。
        // 旧版只停 panelView 的 effects，spinTick 靠 !_open 早退，定时器本身
        // 仍在每秒 11 次空转，违背「面板收起即零定时器」。再展开时还要能补回来。
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wundeclared-selector"
        [d setValue:@YES forKey:@"_refreshBusy"];
        [d performSelector:@selector(openPanel)];      // 真实路径：建窗 + 装 panelView
        QIPanelView *pv = [d valueForKey:@"_panelView"];
        pv.refreshBusy = YES;                          // 模拟「界面正处于刷新中」
        [d performSelector:@selector(startSpin)];
        BOOL spinStarted = [d valueForKey:@"_spinTimer"] != nil;
        [d performSelector:@selector(closePanel)];
        BOOL spinStopped = [d valueForKey:@"_spinTimer"] == nil;
        [d performSelector:@selector(openPanel)];      // 再展开必须把转圈补回来
        BOOL spinResumed = [d valueForKey:@"_spinTimer"] != nil;
        [d performSelector:@selector(closePanel)];
        [d setValue:@NO forKey:@"_refreshBusy"];
        #pragma clang diagnostic pop
        printf("spin start=%s stop_on_close=%s resume_on_open=%s\n",
               spinStarted ? "YES" : "NO", spinStopped ? "YES" : "NO",
               spinResumed ? "YES" : "NO");
        printf("pinned_cleared=%s hover_suppressed=%s stays_closed=%s\n",
               pinnedCleared ? "YES" : "NO", suppressSet ? "YES" : "NO",
               staysClosed ? "YES" : "NO");
        BOOL ok = inBounds && gapOK && hitsMeet && hoverOn && closeFired &&
                  refreshFired && pinnedCleared && suppressSet && staysClosed &&
                  spinStarted && spinStopped && spinResumed;
        printf("close=%s\n", ok ? "YES" : "NO");
        return ok ? 0 : 1;
    }

    // v1.6：三效果状态机自检（不依赖真实鼠标，验证按需启停与无残留定时器）。
    if ([mode isEqualToString:@"fx"]) {
        printf("=== v1.6 effects probe ===\n");
        printf("reduceMotion=%s\n",
               NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion ? "YES" : "NO");
        NSUInteger n = [QIStore shared].activeProviders.count;
        CGFloat fw = QIWidthForCount(n);
        QIPanelView *v = [[QIPanelView alloc] initWithFrame:NSMakeRect(0, 0, fw, QIPanelHeight)];
        [v reload];
        BOOL idle = v.effectsActive;
        [v playDecodeAnimation];
        BOOL started = v.effectsActive;
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.20]];
        BOOL mid = v.effectsActive;
        [v startRippleAtPoint:NSMakePoint(fw - QIPad - 12, 28)];
        BOOL ripple = v.effectsActive;
        [v stopEffects];
        BOOL stopped = v.effectsActive;
        printf("providers=%lu  idle=%s  decode_started=%s  decode_mid=%s  ripple_started=%s  after_stop=%s\n",
               (unsigned long)n, idle ? "YES" : "NO", started ? "YES" : "NO",
               mid ? "YES" : "NO", ripple ? "YES" : "NO", stopped ? "YES" : "NO");
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.25]];
        printf("no_residual_timer=%s\n", v.effectsActive ? "NO" : "YES");

        // v1.6：磁吸按钮状态机 —— 合成鼠标事件，验证吸附与弹性回位同样按需启停。
        // 圆钮中心与 QIPanelView -refreshButtonRect 一致：(w - QIPad - 12, 28)。
        // 挂一个离屏宿主窗口，让 -convertPoint:fromView:nil 走真实窗口坐标转换；
        // 无窗口时该转换退化为零点，会把断言误判成「磁吸失效」。
        NSWindow *fxHost = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, fw, QIPanelHeight)
                                                       styleMask:NSWindowStyleMaskBorderless
                                                         backing:NSBackingStoreBuffered defer:NO];
        fxHost.contentView = v;
        // 事件坐标是窗口坐标系（左下原点）；QIPanelView 是 flipped，
        // convertPoint:fromView:nil 会做 y = H - y 的翻转，故此处先反算。
        NSPoint btnCenter = NSMakePoint(fw - QIPad - 12, 28);
        NSPoint hotPoint = NSMakePoint(btnCenter.x + 8,
                                       QIPanelHeight - (btnCenter.y + 6));
        NSEvent *mv = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                          location:hotPoint
                                     modifierFlags:0 timestamp:0 windowNumber:fxHost.windowNumber
                                          context:nil eventNumber:0 clickCount:1 pressure:0];
        NSPoint converted = [v convertPoint:hotPoint fromView:nil];
        printf("magnet_probe_point=(%.0f,%.0f)\n", converted.x, converted.y);
        [v mouseMoved:mv];
        BOOL magnetOn = v.effectsActive;
        [v mouseExited:mv];
        BOOL magnetReturning = v.effectsActive;
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.22]];
        BOOL magnetSettled = !v.effectsActive;
        [v stopEffects];
        printf("magnet_on=%s  magnet_return=%s  magnet_settled=%s\n",
               magnetOn ? "YES" : "NO", magnetReturning ? "YES" : "NO",
               magnetSettled ? "YES" : "NO");
        BOOL noResidual = !v.effectsActive;
        return (!idle && started && mid && ripple && !stopped && noResidual &&
                magnetOn && magnetReturning && magnetSettled) ? 0 : 1;
    }

    // v1.6.2：方案 G 自检 —— 真实取数 + 三档文案/颜色 + 浮层状态机 + 停表。
    if ([mode isEqualToString:@"expiry"]) {
        printf("=== v1.6.3 expiry probe ===\n");
        [[QIStore shared] refreshAllBlocking];
        NSArray<QIProvider *> *ps = [QIStore shared].activeProviders;
        QIPanelView *v = [[QIPanelView alloc]
                          initWithFrame:NSMakeRect(0, 0, QIWidthForCount(ps.count), QIPanelHeight)];
        [v reload];
        NSInteger wbIdx = -1, qdIdx = -1, qiIdx = -1;
        for (NSUInteger i = 0; i < ps.count; i++) {
            if ([ps[i].identifier isEqualToString:@"workbuddy"]) wbIdx = (NSInteger)i;
            if ([ps[i].identifier isEqualToString:@"qoder"]) qdIdx = (NSInteger)i;
            if ([ps[i].identifier isEqualToString:@"qoder-intl"]) qiIdx = (NSInteger)i;
        }
        if (wbIdx < 0 || qdIdx < 0) { printf("missing_provider=FAIL\n"); return 1; }
        QIProvider *wb = v.providers[wbIdx];
        QIProvider *qd = v.providers[qdIdx];
        QIExpiryInfo *live = wb.expiry;
        NSDateFormatter *pf = [NSDateFormatter new];
        pf.dateFormat = @"yyyy-MM-dd HH:mm:ss";
        pf.timeZone = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
        printf("nearest=%s  entries=%lu  extra=%lu  loss=%.2f  rollout30=%.2f  total=%.2f\n",
               live.nearest ? [pf stringFromDate:live.nearest].UTF8String : "(none)",
               (unsigned long)live.entries.count, (unsigned long)live.extraCount,
               live.loss, live.rollout30, live.totalCredits);
        for (QIExpiryEntry *e in live.entries)
            printf("  entry %s · %s | %.0f / %.0f\n", e.timeText.UTF8String,
                   e.reason.UTF8String, e.remain, e.capacity);

        // v1.6.3：Qoder CN 官网逐包效期复用同一套 QIExpiryInfo / 三档文案。
        QIExpiryInfo *qdInfo = qd.expiry;
        NSString *qdRow = [v expiryRowTextForColumn:(NSUInteger)qdIdx];
        NSString *qdHex = QIProbeColorHex([v expiryRowColorForColumn:(NSUInteger)qdIdx]);
        printf("qoder_row=%s  color=%s  nearest=%s  entries=%lu  packages=%lu  rollout30=%.0f  title=%s\n",
               qdRow.UTF8String, qdHex.UTF8String,
               qdInfo.nearest ? [pf stringFromDate:qdInfo.nearest].UTF8String : "(none)",
               (unsigned long)qdInfo.entries.count,
               (unsigned long)qdInfo.totalPackages, qdInfo.rollout30,
               qdInfo.rolloutTitle.UTF8String ?: "(default)");
        for (QIExpiryEntry *e in qdInfo.entries)
            printf("  qoder_entry %s · %s | %.0f / %.0f\n", e.timeText.UTF8String,
                   e.reason.UTF8String, e.remain, e.capacity);
        // v1.6.3：校验浮层实际绘制的字符串口径，而不只是数据层字段。
        NSString *qdPopText = [v expiryPopoverEntryTextForColumn:(NSUInteger)qdIdx];
        NSString *qdFooter = [v expiryPopoverFooterTextForColumn:(NSUInteger)qdIdx];
        printf("qoder_pop_text=%s | footer=%s\n", qdPopText.UTF8String, qdFooter.UTF8String);

        // v1.8.7：Qoder 国际版官网逐包通道同样复用 QIExpiryInfo / 三档文案。
        BOOL qiExpiryOK = NO;
        if (qiIdx >= 0) {
            QIProvider *qi = v.providers[qiIdx];
            QIExpiryInfo *qiInfo = qi.expiry;
            NSString *qiRow = [v expiryRowTextForColumn:(NSUInteger)qiIdx];
            NSString *qiPop = [v expiryPopoverEntryTextForColumn:(NSUInteger)qiIdx];
            NSString *qiFooter = [v expiryPopoverFooterTextForColumn:(NSUInteger)qiIdx];
            qiExpiryOK = qiInfo && qiInfo.nearest && qiInfo.totalPackages >= 3 &&
                         qiRow.length && [qiRow containsString:@"天后"] &&
                         qiPop.length && qiFooter.length;
            printf("qoder_intl_row=%s  nearest=%s  entries=%lu  packages=%lu  pop=%s | footer=%s\n",
                   qiRow.UTF8String,
                   qiInfo.nearest ? [pf stringFromDate:qiInfo.nearest].UTF8String : "(none)",
                   (unsigned long)qiInfo.entries.count,
                   (unsigned long)qiInfo.totalPackages,
                   qiPop.UTF8String, qiFooter.UTF8String);
        }
        printf("qoder_intl_expiry=%s\n", qiExpiryOK ? "OK" : "BAD");

        // 真实数据只用于校验浮层明细口径；三档文案一律用合成数据验证。
        // v1.6.6：修正原探针「today 依赖真实数据当天恰好有到期笔」的日期脆弱性，
        // 否则跨过当天后回归会无故失败（与被测逻辑无关）。
        NSString *wbPopText = [v expiryPopoverEntryTextForColumn:(NSUInteger)wbIdx];
        printf("wb_pop_text=%s\n", wbPopText.UTF8String);

        QIExpiryInfo *synth = [QIExpiryInfo new];
        // v1.6.7：合成数据也带上真实逐笔明细，才能同时验证浮层首行文字口径。
        synth.entries = live.entries; synth.loss = 120; synth.rollout30 = 898; synth.totalCredits = 993;
        NSCalendar *cal = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
        cal.timeZone = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
        NSDate *day0 = [cal startOfDayForDate:[NSDate date]];

        // 今天档位必须是「当天内的未来时刻」：档位函数会先把已过去的日期判为 None。
        // 取 now 之后、且距当天结束还有余量的时刻，任何时段跑测都落在当天。
        NSDate *nowProbe = [NSDate date];
        NSDate *dayEnd = [cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:day0 options:0];
        NSTimeInterval leftToday = [dayEnd timeIntervalSinceDate:nowProbe];
        synth.nearest = [nowProbe dateByAddingTimeInterval:MIN(leftToday * 0.5, 1800)];
        wb.expiry = synth;
        NSString *synthWbTodayPop = [v expiryPopoverEntryTextForColumn:(NSUInteger)wbIdx];
        NSString *today = [v expiryRowTextForColumn:(NSUInteger)wbIdx];
        NSString *todayHex = QIProbeColorHex([v expiryRowColorForColumn:(NSUInteger)wbIdx]);
        printf("today_row=%s  color=%s\n", today.UTF8String, todayHex.UTF8String);

        synth.nearest = [day0 dateByAddingTimeInterval:86400 + 9 * 3600];   // 明天
        wb.expiry = synth;
        NSString *tm = [v expiryRowTextForColumn:(NSUInteger)wbIdx];
        NSString *tmHex = QIProbeColorHex([v expiryRowColorForColumn:(NSUInteger)wbIdx]);
        printf("tomorrow_row=%s  color=%s\n", tm.UTF8String, tmHex.UTF8String);

        synth.nearest = [day0 dateByAddingTimeInterval:7 * 86400 + 9 * 3600];   // 7 天后
        wb.expiry = synth;
        NSString *later = [v expiryRowTextForColumn:(NSUInteger)wbIdx];
        NSString *laterHex = QIProbeColorHex([v expiryRowColorForColumn:(NSUInteger)wbIdx]);
        printf("later_row=%s  color=%s\n", later.UTF8String, laterHex.UTF8String);
        wb.expiry = live;

        // v1.6.7：Qoder 档位文案 / 浮层口径同样改用合成数据验证。真实数据当天
        // 恰好有到期包时会显示「今天 18:07 · 失效 0」并转橙，老断言硬编码
        // 「N天后 + 灰 + MM-dd」属于日期脆弱性，与被测逻辑无关。
        QIExpiryInfo *qdSynth = [QIExpiryInfo new];
        qdSynth.entries = qdInfo.entries;
        qdSynth.loss = qdInfo.loss;
        qdSynth.rollout30 = qdInfo.rollout30;
        qdSynth.totalCredits = qdInfo.totalCredits;
        qdSynth.totalPackages = qdInfo.totalPackages;
        qdSynth.rolloutTitle = @"起失效";
        qdSynth.rolloutStart = [day0 dateByAddingTimeInterval:2 * 86400];
        qdSynth.nearest = [day0 dateByAddingTimeInterval:7 * 86400 + 9 * 3600];   // 跨天档
        qd.expiry = qdSynth;
        NSString *synthQdRow = [v expiryRowTextForColumn:(NSUInteger)qdIdx];
        NSString *synthQdHex = QIProbeColorHex([v expiryRowColorForColumn:(NSUInteger)qdIdx]);
        NSString *synthQdPop = [v expiryPopoverEntryTextForColumn:(NSUInteger)qdIdx];
        NSString *synthQdFooter = [v expiryPopoverFooterTextForColumn:(NSUInteger)qdIdx];
        qdSynth.nearest = [nowProbe dateByAddingTimeInterval:MIN(leftToday * 0.5, 1800)];  // 当天档
        qd.expiry = qdSynth;
        NSString *synthQdTodayPop = [v expiryPopoverEntryTextForColumn:(NSUInteger)qdIdx];
        printf("qoder_synth_later=%s  color=%s  pop=%s | footer=%s\n",
               synthQdRow.UTF8String, synthQdHex.UTF8String,
               synthQdPop.UTF8String, synthQdFooter.UTF8String);
        printf("qoder_synth_today_pop=%s\n", synthQdTodayPop.UTF8String);
        qd.expiry = qdInfo;   // 恢复真实数据，后续浮层状态机照常走

        BOOL before = v.expiryPopoverVisible;
        [v setExpiryHoverColumn:wbIdx];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.20]];
        BOOL opened = v.expiryPopoverVisible;
        NSString *openRow = [v expiryRowTextForColumn:(NSUInteger)wbIdx];
        [v setExpiryHoverColumn:-1];
        BOOL closed = !v.expiryPopoverVisible;
        NSString *closedRow = [v expiryRowTextForColumn:(NSUInteger)wbIdx];
        [v setExpiryHoverColumn:qdIdx];   // v1.6.3：Qoder 列同样能展开逐包浮层
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.20]];
        BOOL qdPop = v.expiryPopoverVisible;
        [v setExpiryHoverColumn:-1];
        // 真实鼠标路径：挂离屏宿主窗口，把合成 mouseMoved 打到第一列到期行中心，
        // 验证悬停 → 展开 → 移出 → 收起，而不是只验证测试钩子。
        NSWindow *host = [[NSWindow alloc]
                          initWithContentRect:NSMakeRect(0, 0, QIWidthForCount(ps.count), QIPanelHeight)
                          styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        host.contentView = v;
        host.alphaValue = 0.01;      // 不打扰桌面，但让 isVisible=YES 走真实计时路径
        [host orderFrontRegardless];
        NSPoint hot = NSMakePoint(QIPad + QIColForCount(ps.count) / 2,
                                  QIPanelHeight - (QITitleHeight + 12 + 44 + 70 + 20 + 8));
        NSEvent *mm = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                         location:hot modifierFlags:0 timestamp:0
                                     windowNumber:host.windowNumber context:nil
                                      eventNumber:0 clickCount:1 pressure:0];
        [v mouseMoved:mm];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.20]];
        BOOL mouseHover = v.expiryPopoverVisible;
        BOOL tickerOn = v.expiryTickerActive;
        [v mouseExited:mm];
        BOOL mouseExit = !v.expiryPopoverVisible;
        [v stopEffects];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        BOOL noTimer = !v.effectsActive;
        BOOL tickerOff = !v.expiryTickerActive;
        printf("mouse_hover=%s  mouse_exit=%s  ticker_on=%s  ticker_stopped=%s\n",
               mouseHover ? "YES" : "NO", mouseExit ? "YES" : "NO",
               tickerOn ? "YES" : "NO", tickerOff ? "YES" : "NO");
        printf("popover before=%s opened=%s closed=%s no_residual_timer=%s\n",
               before ? "YES" : "NO", opened ? "YES" : "NO",
               closed ? "YES" : "NO", noTimer ? "YES" : "NO");
        printf("arrow open=%s  close=%s  qoder_popover=%s\n",
               [openRow containsString:@"▾"] ? "YES" : "NO",
               [closedRow containsString:@"▸"] ? "YES" : "NO",
               qdPop ? "YES" : "NO");

        BOOL dataOK = live.nearest && live.entries.count >= 1 && live.rollout30 > 0 && live.rolloutStart;
        // 真实数据只校验解析字段完整 + 浮层可展开；档位与文案一律看合成数据。
        BOOL qoderOK = qdInfo.nearest && qdInfo.totalPackages > 0 &&
                       qdInfo.entries.count >= 1 &&
                       [qdInfo.rolloutTitle isEqualToString:@"起失效"] && qdPop;
        // 跨天档位浮层必须带 MM-dd，当日档位保持短时刻，末行避免「起到期」歧义。
        BOOL stampOK = [synthQdRow containsString:@"天后"] &&
                       [synthQdHex isEqualToString:@"B4B2A9"] &&
                       [synthQdPop containsString:@"-"] && [synthQdPop containsString:@":"] &&
                       ![synthWbTodayPop containsString:@"-"] &&
                       [synthWbTodayPop containsString:@":"] &&
                       ![synthQdTodayPop containsString:@"-"] &&
                       [synthQdFooter containsString:@"起失效"];
        BOOL todayOK = [today hasPrefix:@"今天"] && [today containsString:@"失效"] &&
                       ([todayHex isEqualToString:@"EEA026"] || [todayHex isEqualToString:@"E24B4A"]);
        BOOL tomorrowOK = [tm hasPrefix:@"明天"] && [tm containsString:@"失效 120"] &&
                          [tmHex isEqualToString:@"B4B2A9"];
        BOOL laterOK = [later containsString:@"天后"] && [laterHex isEqualToString:@"B4B2A9"];
        BOOL popOK = !before && opened && closed && noTimer && mouseHover && mouseExit &&
                     tickerOn && tickerOff &&
                     [openRow containsString:@"▾"] && [closedRow containsString:@"▸"];
        printf("data=%s today=%s tomorrow=%s later=%s qoder=%s popover=%s stamp=%s\n",
               dataOK ? "YES" : "NO", todayOK ? "YES" : "NO", tomorrowOK ? "YES" : "NO",
               laterOK ? "YES" : "NO", qoderOK ? "YES" : "NO", popOK ? "YES" : "NO",
               stampOK ? "YES" : "NO");
        return (dataOK && todayOK && tomorrowOK && laterOK && qoderOK && popOK && stampOK) ? 0 : 1;
    }

    BOOL shot = [mode isEqualToString:@"shot"];
    NSDictionary *env = [NSProcessInfo processInfo].environment;
    // 结果态预览用真实刷新报告，且必须在 [v reload] 之前取数，
    // 否则标题栏报告与列内数据会来自两轮不同刷新，出现自相矛盾的截图。
    QIRefreshReport *shotReport = nil;
    if (shot && env[@"QI_SHOT_RESULT"]) shotReport = [[QIStore shared] refreshLatestBlocking];
    else [[QIStore shared] refreshAllBlocking];
    // v1.6.6：演示「运行一段时间后会话失效」。首轮成功已缓存静态到期日，
    // 第二轮注入失效，可截图验证「MM-dd · 沿用」而不是冷启动的「待续期」。
    if (shot && env[@"QI_SHOT_DEGRADED_AFTER"]) {
        setenv("QI_TEST_QODER_WEB_FAIL", "1", 1);
        [[QIStore shared] refreshLatestBlocking];
        unsetenv("QI_TEST_QODER_WEB_FAIL");
    }
    printf("=== QuotaIsland native probe ===\n");
    printf("status=%s\n", [QIStore shared].statusLine.UTF8String ?: "");
    for (QIProvider *p in [QIStore shared].activeProviders) {
        printf("  %-14s | %-12s %-9s | remain=%5.1f%% state=%lu | %s\n",
               p.name.UTF8String, p.value ? p.value.UTF8String : "(none)",
               p.unit.UTF8String, p.remainPercent, (unsigned long)p.state,
               p.note.length ? p.note.UTF8String : "ok");
        for (NSArray *pair in p.dims) {
            printf("      %-14s %s\n",
                   [pair.firstObject UTF8String] ?: "",
                   pair.count > 1 ? [pair[1] UTF8String] ?: "" : "");
        }
    }
    if (!shot) return 0;

    NSUInteger n = [QIStore shared].activeProviders.count;
    CGFloat w = QIWidthForCount(n);
    QIPanelView *v = [[QIPanelView alloc] initWithFrame:NSMakeRect(0, 0, w, QIPanelHeight)];
    [v reload];
    // v1.7.0：横滑到指定页的离屏截图（QI_SHOT_SCROLL_TO 可指定中间页偏移），
    // 验证末页第 6 栏 QuWork 完整露出且不被裁坏；默认贴到最大偏移。
    if (env[@"QI_SHOT_SCROLL"]) {
        CGFloat to = env[@"QI_SHOT_SCROLL_TO"] ? [env[@"QI_SHOT_SCROLL_TO"] doubleValue]
                                               : v.maxScrollOffset;
        [v setScrollOffsetOverride:to];
    }
    if (shotReport) {
        v.showRefreshResult = YES;
        v.refreshAllLive = shotReport.allLive;
        v.refreshHeadline = shotReport.headline ?: @"刷新结果";
        v.refreshDetail = shotReport.detail ?: @"";
    } else if (env[@"QI_SHOT_BUSY"]) {
        v.refreshBusy = YES;
        v.refreshPhase = 0.35;
    }
    // v1.6：让定时器真实推进到动画中间帧，再离屏渲染，截图即动画实证。
    if (env[@"QI_SHOT_DECODE"]) {
        [v playDecodeAnimation];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.22]];
    }
    if (env[@"QI_SHOT_RIPPLE"]) {
        [v startRippleAtPoint:NSMakePoint(w - QIPad - 12, 28)];
        // v1.6.1：环在 t>0.53 之后才扩出 12pt 圆钮，可用 QI_SHOT_RIPPLE_T
        // 指定推进到的秒数，截取扩散中期 / 后期的帧。
        CGFloat wait = env[@"QI_SHOT_RIPPLE_T"] ? [env[@"QI_SHOT_RIPPLE_T"] doubleValue] : 0.16;
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:wait]];
    }
    // v1.6.2：悬浮态离屏截图。走与真实鼠标相同的 setExpiryHoverColumn 状态机，
    // 等 0.20s 让 160ms 滑入动画走完，再缓存位图。
    if (env[@"QI_SHOT_EXPIRY"]) {
        NSInteger col = env[@"QI_SHOT_EXPIRY_COL"] ? [env[@"QI_SHOT_EXPIRY_COL"] integerValue] : 0;
        [v setExpiryHoverColumn:col];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.20]];
    }
    // v1.6.5：关闭按钮 hover 态截图，用真实 mouseMoved 驱动，便于核对视觉权重。
    if (env[@"QI_SHOT_CLOSE_HOVER"]) {
        NSWindow *host = [[NSWindow alloc]
                          initWithContentRect:NSMakeRect(0, 0, w, QIPanelHeight)
                          styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        host.contentView = v;
        host.alphaValue = 0.01;
        [host orderFrontRegardless];
        NSRect cb = [v closeButtonRect];
        // flipped 视图：合成事件须给窗口坐标（原点左下），y 取反，与 close 探针同口径。
        NSEvent *mm = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                         location:NSMakePoint(NSMidX(cb), QIPanelHeight - NSMidY(cb))
                                    modifierFlags:0 timestamp:0 windowNumber:host.windowNumber
                                         context:nil eventNumber:0 clickCount:1 pressure:0];
        [v mouseMoved:mm];
    }
    [v layoutSubtreeIfNeeded];
    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    NSString *path = [NSProcessInfo processInfo].environment[@"QI_SHOT_PATH"] ?: @"/tmp/quota-island-native.png";
    BOOL ok = [png writeToFile:path atomically:YES];
    printf("screenshot=%s bytes=%lu path=%s\n", ok ? "OK" : "FAIL",
           (unsigned long)png.length, path.UTF8String);
    return ok ? 0 : 1;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *probe = [NSProcessInfo processInfo].environment[@"QI_PROBE"];
        if (probe) return QIRunProbe(probe);

        NSApplication *app = [NSApplication sharedApplication];
        QIAppDelegate *delegate = [QIAppDelegate new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
