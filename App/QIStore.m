#import "QIStore.h"
#import "QIWbIpc.h"
#import "QIKeychain.h"
#import "QIWBCredentials.h"
#import "QIQoderWeb.h"
#import "QITraeWeb.h"
#import "QIQuWorkWeb.h"
#import "QIMiniMaxWeb.h"
#import "QIMonkeyCodeWeb.h"
#import "QIQoderIntlWeb.h"   // v1.8.7：国际版官网逐包通道（big_model_credits）
#import "QITeleAgentWeb.h"   // v1.9.0：TeleAgent 积分（Cookie 直连只读）
// v1.8.5：Qoder 国际版走官方 Agent SDK 子进程，复用本文件 QIQoderRunTask，
// 无需独立 Web 模块；路径常量见 QIQoderIntlScriptPath。
#import <CommonCrypto/CommonCrypto.h>
#import <Security/Security.h>
#import <Security/SecKeychain.h>
#import <sqlite3.h>
#import <stdlib.h>
#import <unistd.h>
#import <signal.h>

/// v1.6.6：短重试间隔。生产恒为 60 秒；自检可用 QI_TEST_QODER_RETRY_DELAY 加速，
/// 且必须同时设 QI_TEST_QODER_RETRY=1 才允许在 QI_PROBE 下挂载一次性重试。
/// 两个变量都只在自检进程里出现，生产环境零开销、不改变行为。
static NSTimeInterval QIQoderRetryDelay(void) {
    const char *raw = getenv("QI_TEST_QODER_RETRY_DELAY");
    if (!raw) return (NSTimeInterval)QIQoderFailRetry;
    double v = atof(raw);
    return (v > 0 && v <= 60.0) ? (NSTimeInterval)v : (NSTimeInterval)QIQoderFailRetry;
}

#pragma mark - Model

@implementation QIExpiryEntry
@end
@implementation QIExpiryInfo
@end

@implementation QIProvider
+ (instancetype)withId:(NSString *)identifier name:(NSString *)name {
    QIProvider *p = [QIProvider new];
    p.identifier = identifier;
    p.name = name;
    p.badge = @"";
    p.plan = @"";
    p.value = nil;
    p.unit = @"";
    p.caption = @"";
    p.dims = @[];
    p.remainPercent = 0;
    p.state = QIStatePending;
    p.note = @"等待首次同步";
    p.detail = @"";
    return p;
}
- (id)copyWithZone:(NSZone *)zone {
    QIProvider *p = [QIProvider withId:self.identifier name:self.name];
    p.badge = self.badge; p.plan = self.plan; p.value = self.value;
    p.unit = self.unit; p.caption = self.caption; p.dims = self.dims;
    p.remainPercent = self.remainPercent; p.state = self.state;
    p.note = self.note; p.detail = self.detail;
    p.showNote = self.showNote;   // v1.6.6：快照必须带上「显示 note 行」标志
    p.offersRelogin = self.offersRelogin;   // v1.8.0：快照必须带上「点击可去登录」标志
    p.expiry = self.expiry;   // v1.6.2：快照必须带上逐笔到期，否则悬浮明细为空
    return p;
}
@end

@implementation QIRefreshReport
@end

#pragma mark - Helpers

static NSString *QIFormat(double v, NSUInteger decimals) {
    NSNumberFormatter *f = [NSNumberFormatter new];
    f.numberStyle = NSNumberFormatterDecimalStyle;
    f.usesGroupingSeparator = YES;
    f.groupingSeparator = @",";
    f.minimumFractionDigits = decimals;
    f.maximumFractionDigits = decimals;
    return [f stringFromNumber:@(v)] ?: @"—";
}

static QIState QIStateForRemain(double pct) {
    if (pct < 15) return QIStateCritical;
    if (pct < 35) return QIStateWarning;
    return QIStateOK;
}

/// v1.8.0：仅 WorkBuddy 双源使用的健康度判定。
/// 旧口径用「余额 / 累计发放容量」当剩余比例，分母含已消费的历史奖励且只增不减，
/// 导致比例虚低、误报橙/红。改用两条与累计发放无关的信号：
///   A（主）：可用天数 = 余额 / 近30天日均消耗；<3 红、<7 橙。
///   C（兜底）：最近一笔仍有余额的大额在 3 天内到期（expiry.loss>0）→ 至少橙。
/// 取两者更严重者。日均消耗取不到（cycleUsed<=0）时 A 不触发，只留 C。
/// 其余四来源口径本就正确，仍走 QIStateForRemain，不受影响。
QIState QIStateForWBHealth(double balance, double cycleUsed30d,
                           NSDate * _Nullable nearest, double loss) {
    QIState a = QIStateOK;
    if (cycleUsed30d > 0 && balance > 0) {
        double dailyBurn = cycleUsed30d / 30.0;
        double days = balance / dailyBurn;
        if (days < 3) a = QIStateCritical;
        else if (days < 7) a = QIStateWarning;
    }
    QIState c = QIStateOK;
    if (loss > 0 && nearest && [nearest timeIntervalSinceNow] < 3 * 86400)
        c = QIStateWarning;
    return a > c ? a : c;   // 枚举按严重程度递增：OK<Warning<Critical
}

static double QINum(id v) {
    if ([v isKindOfClass:NSString.class]) return [(NSString *)v doubleValue];
    if ([v isKindOfClass:NSNumber.class]) return [(NSNumber *)v doubleValue];
    return 0;
}

/// 计费接口的时间串是北京时间（不带时区后缀），统一按 +08:00 解析与展示，
/// 避免用户在其他时区时倒计时与「今天 / 明天」判断错位。
static NSTimeZone *QIBillingTimeZone(void) {
    return [NSTimeZone timeZoneWithName:@"Asia/Shanghai"] ?: NSTimeZone.localTimeZone;
}

/// v1.7.2：降级时把副标题恢复成该来源的静态标签。成功路径会把 plan 改写成
/// 「体验版 · 积分余额 · 直连」「手动令牌 · 用量百分比制」这类动态文案，
/// 若失败时不还原，就会出现「数据不可用」却仍标着「· 直连」的自相矛盾卡片。
static NSString *QIDefaultPlan(NSString *identifier) {
    static NSDictionary<NSString *, NSString *> *m; static dispatch_once_t once;
    dispatch_once(&once, ^{
        m = @{ @"cursor": @"用量百分比制", @"workbuddy": @"体验版 · 积分余额",
               @"wb-intl": @"Free · 积分余额", @"qoder": @"资源包",
               @"trae": @"积分计费 · 逐包到期", @"quwork": @"永久 / 限时积分",
               @"minimax": @"付费 / 免费积分", @"monkeycode": @"积分余额 · 毫积分换算" };
    });
    return m[identifier] ?: @"";
}

static void QIMarkUnavailable(QIProvider *p, NSString *reason) {
    p.value = nil;
    p.caption = reason;
    p.dims = @[@[@"—", @"—"], @[@"—", @"—"], @[@"—", @"—"], @[@"—", @"—"]];
    p.remainPercent = 0;
    p.state = QIStateUnavailable;
    p.note = reason;
    p.expiry = nil;   // v1.6.2：取数失败时不能沿用上一轮的到期明细
    // v1.7.2：一并清掉上一轮成功态的残留，避免半新半旧的快照。
    p.showNote = NO;
    p.unit = @"";
    p.plan = QIDefaultPlan(p.identifier);
}

#pragma mark - Environment resolution (GUI-launched apps have a minimal PATH)

/// GUI 启动的 .app 默认 PATH 只有 /usr/bin:/bin:/usr/sbin:/sbin，
/// 既没有 WorkBuddy 自带 node，也没有 ~/.local/bin 里的 qoderclicn。
/// 因此 Qoder 子进程必须显式注入 PATH，否则会误报「数值不闭合」。
static NSString *_Nullable QIResolveNodePath(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *configured = [ud stringForKey:@"QI.nodePath.v1"];
    if (configured.length && [fm isExecutableFileAtPath:configured]) return configured;
    NSString *fromEnv = [NSProcessInfo processInfo].environment[@"QI_NODE_PATH"];
    if (fromEnv.length && [fm isExecutableFileAtPath:fromEnv]) return fromEnv;
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:
                     @".workbuddy/binaries/node/versions"];
    for (NSString *v in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
        NSString *cand = [[dir stringByAppendingPathComponent:v]
                          stringByAppendingPathComponent:@"bin/node"];
        if ([fm isExecutableFileAtPath:cand]) return cand;
    }
    for (NSString *cand in @[@"/opt/homebrew/bin/node", @"/usr/local/bin/node", @"/usr/bin/node"]) {
        if ([fm isExecutableFileAtPath:cand]) return cand;
    }
    return nil;
}

#pragma mark - Qoder subprocess runner (v1.7.1)

/// 生产超时 30s：本机正常一次 Qoder 取数约 3.3s，脚本自带的 120s bail 太晚，
/// 会把串行刷新队列里的另外 5 个来源一起卡住。自检可压到 1s 验证看门狗。
static NSTimeInterval QIQoderTaskTimeout(void) {
    const char *raw = getenv("QI_TEST_QODER_TIMEOUT");
    if (raw) { double v = atof(raw); if (v > 0 && v <= 120.0) return (NSTimeInterval)v; }
    return 30.0;
}

/// 自检钩子：允许把取数脚本换成本地 fixture，覆盖空输出 / 截断 / 非零退出 / 挂起。
/// 生产环境无此变量，行为与用户设置里的脚本路径完全一致。
static NSString *QIQoderScriptPath(void) {
    const char *test = getenv("QI_TEST_QODER_SCRIPT");
    if (test && test[0]) return @(test);
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"QI.qoderScript.v1"];
    if (saved.length) return saved;
    return QIPrivateConfig(@"qoderScriptPath") ?: @"";
}

/// v1.8.5：Qoder 国际版 helper 路径。helper 用 import.meta.url 相对定位
/// @qoder-ai/qoder-agent-sdk 与 qodercli，因此必须放在 SDK 的 node_modules 同级目录。
/// 自检钩子可注入 fixture；生产默认指向用户已装好的 SDK 测试目录。
static NSString *QIQoderIntlScriptPath(void) {
    const char *test = getenv("QI_TEST_QODER_INTL_SCRIPT");
    if (test && test[0]) return @(test);
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"QI.qoderIntlScript.v1"];
    if (saved.length) return saved;
    return QIPrivateConfig(@"qoderIntlScriptPath") ?: @"";
}

/// 返回 mkstemp 建好的临时文件（fd 由调用方包装成 NSFileHandle 并最终关闭）。
/// 名字带 PID：多个 QuotaIsland 实例（工程 dist 版 + /Applications 版）同时运行时
/// 互不干扰；被强制退出留下的孤儿文件也能在下一次启动时按 PID 前缀安全回收。
static NSString *_Nullable QIQoderTempFile(NSString *tag, int *fdOut) {
    NSString *tpl = [NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"qi-qoder-%d-%@-XXXXXX", getpid(), tag]];
    char *buf = strdup(tpl.fileSystemRepresentation);
    if (!buf) return nil;
    int fd = mkstemp(buf);
    NSString *path = fd >= 0 ? @(buf) : nil;
    free(buf);
    if (fd < 0) return nil;
    *fdOut = fd;
    return path;
}

/// 进程退出时清掉本进程自己的临时文件。正常的 QIQoderRunTask 每条分支都会删，
/// 但自检探针 / 用户强退会在刷新途中 exit()，留下一对 out/err。
/// atexit 能覆盖 exit() / 正常退出（SIGKILL 除外，那种由启动时的 10 分钟扫描兜底）。
static void QIQoderCleanupOwnTempFiles(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = NSTemporaryDirectory();
    NSString *own = [NSString stringWithFormat:@"qi-qoder-%d-", getpid()];
    for (NSString *f in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
        if (![f hasPrefix:own]) continue;
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:f] error:NULL];
    }
}

/// 每个进程只扫一次：清掉 10 分钟前被强制退出留下的孤儿文件。
/// 只匹配本 App 的前缀，且按修改时间过滤，不会误删正在运行的实例的输出。
static void QIQoderSweepStaleTempFiles(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        atexit(QIQoderCleanupOwnTempFiles);
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dir = NSTemporaryDirectory();
        NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-600];
        for (NSString *f in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
            if (![f hasPrefix:@"qi-qoder-"]) continue;
            NSString *p = [dir stringByAppendingPathComponent:f];
            NSDate *m = [fm attributesOfItemAtPath:p error:NULL][NSFileModificationDate];
            if (m && [m compare:cutoff] == NSOrderedAscending) [fm removeItemAtPath:p error:NULL];
        }
    });
}

static NSString *QIQoderTrim(NSString *s, NSUInteger cap) {
    NSString *t = [(s ?: @"") stringByTrimmingCharactersInSet:
                   NSCharacterSet.whitespaceAndNewlineCharacterSet];
    t = [t stringByReplacingOccurrencesOfString:@"\n" withString:@" · "];
    return t.length > cap ? [t substringToIndex:cap] : t;
}

/// 把「真实退出码 + stderr + stdout 形态」翻译成人话。
/// v1.7.1：旧版 !data.length 一律写死「node / PATH 异常」，把 SDK 超时、
/// CLI 未登录、JSON 截断、node 启动失败全部误报成环境配置错误，
/// 用户因此永远看不到真正原因。transient=YES 表示值得立刻重跑一次。
static NSString *_Nullable QIQoderFailureReason(NSDictionary *r, BOOL *transient) {
    *transient = NO;
    if (QIBoolValue(r[@"launchFailed"]))
        return @"Qoder 子进程启动失败（node 不可执行）";
    if (QIBoolValue(r[@"timedOut"])) {
        *transient = YES;
        return [NSString stringWithFormat:@"Qoder 取数超时（%.0fs 未退出，已终止）",
                QIDouble(r[@"elapsed"])];
    }
    int st = [r[@"status"] intValue];
    NSString *e = r[@"stderr"] ?: @"";
    NSString *tail = e.length ? [NSString stringWithFormat:@" · %@", QIQoderTrim(e, 160)] : @"";
    if (st == 2 || [e containsString:@"TIMEOUT:"]) {
        *transient = YES;
        return [NSString stringWithFormat:@"Qoder SDK 取数超时（120s）%@", tail];
    }
    if (st == 1 || [e containsString:@"FETCH_FAILED"]) {
        *transient = YES;
        return [NSString stringWithFormat:@"Qoder CLI 取数失败（退出码 %d）%@", st, tail];
    }
    if (st == 3 || [e containsString:@"CHECK_FAILED"])
        return [NSString stringWithFormat:@"Qoder 数值校验不通过（退出码 %d）%@", st, tail];
    NSData *out = r[@"out"] ?: [NSData data];
    if (!out.length) {
        *transient = YES;
        return [NSString stringWithFormat:@"Qoder 脚本无输出（退出码 %d，脚本提前退出）%@", st, tail];
    }
    if (!QIBoolValue(r[@"jsonValid"])) {
        *transient = YES;
        return [NSString stringWithFormat:@"Qoder 输出不完整 / 非 JSON（退出码 %d，%luB）%@",
                st, (unsigned long)out.length, tail];
    }
    if (st != 0) {
        *transient = YES;
        return [NSString stringWithFormat:@"Qoder 脚本异常退出（退出码 %d）%@", st, tail];
    }
    return nil;
}

/// 一次性、有界、可诊断地执行 usage-fetch.mjs json。
/// ① stdout/stderr 重定向到临时普通文件而不是 NSPipe：node 对普通文件同步写，
///    process.exit() 紧贴 console.log 不会丢字节；也不会因 SDK 派生的孙进程
///    继承管道写端而让 readDataToEndOfFile 永远等不到 EOF。
/// ② 用 terminationHandler + 信号量做有界等待，并显式取回 terminationStatus：
///    旧版完全不读退出码，也不 reap 子进程。
/// ③ 清洗 NODE_OPTIONS / NODE_PATH 等注入变量，避免 GUI 与终端环境不一致时
///    node 在加载 ESM 前就被外部 shim 劫持而静默退出。
/// ④ 临时文件用完即删，不落盘任何凭据或用量数据。
static NSDictionary<NSString *, id> *QIQoderRunTask(NSString *node, NSString *script,
                                                    NSTimeInterval timeout) {
    NSDate *t0 = [NSDate date];
    QIQoderSweepStaleTempFiles();
    NSFileManager *fm = NSFileManager.defaultManager;
    int outFD = -1, errFD = -1;
    NSString *outPath = QIQoderTempFile(@"out", &outFD);
    NSString *errPath = QIQoderTempFile(@"err", &errFD);
    NSMutableDictionary *r = [@{
        @"launchFailed": @YES, @"timedOut": @NO, @"status": @(-1),
        @"out": [NSData data], @"stderr": @"", @"elapsed": @(0.0),
        @"jsonValid": @NO, @"reason": @"", @"transient": @NO,
    } mutableCopy];
    if (!outPath || !errPath) {
        if (outFD >= 0) close(outFD);
        if (errFD >= 0) close(errFD);
        if (outPath) [fm removeItemAtPath:outPath error:NULL];
        if (errPath) [fm removeItemAtPath:errPath error:NULL];
        r[@"elapsed"] = @(-[t0 timeIntervalSinceNow]);
        r[@"reason"] = @"Qoder 临时输出文件创建失败";
        return r;
    }
    NSFileHandle *outFH = [[NSFileHandle alloc] initWithFileDescriptor:outFD closeOnDealloc:YES];
    NSFileHandle *errFH = [[NSFileHandle alloc] initWithFileDescriptor:errFD closeOnDealloc:YES];

    NSTask *task = [NSTask new];
    task.launchPath = node;
    task.arguments = @[script, @"json"];
    task.currentDirectoryPath = [script stringByDeletingLastPathComponent];
    NSMutableDictionary *env = [[NSProcessInfo processInfo].environment mutableCopy];
    NSString *nodeDir = [node stringByDeletingLastPathComponent];
    NSString *home = NSHomeDirectory();
    env[@"PATH"] = [NSString stringWithFormat:@"%@:%@:%@:%@:%@:%@",
                    nodeDir,
                    [home stringByAppendingPathComponent:@".local/bin"],
                    [home stringByAppendingPathComponent:@".qoder-cn/entry"],
                    @"/opt/homebrew/bin", @"/usr/local/bin",
                    env[@"PATH"] ?: @"/usr/bin:/bin:/usr/sbin:/sbin"];
    for (NSString *k in @[@"NODE_OPTIONS", @"NODE_PATH", @"NODE_INSPECT",
                          @"NODE_REPL_EXTERNAL_MODULE", @"ELECTRON_RUN_AS_NODE",
                          // v1.8.5：Qoder 国际版走本机 CLI 登录态，外部若设了 PAT
                          // 会让 SDK 查到另一个账号；统一清空，杜绝跨账号串数。
                          @"QODER_PERSONAL_ACCESS_TOKEN", @"QODER_QUOTA_AUTH_MODE"]) {
        [env removeObjectForKey:k];
    }
    task.environment = env;
    task.standardOutput = outFH;
    task.standardError = errFH;

    __block int exitStatus = -1;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    task.terminationHandler = ^(NSTask *t) {
        exitStatus = (int)t.terminationStatus;
        dispatch_semaphore_signal(sem);
    };
    BOOL launched = NO;
    @try { [task launch]; launched = YES; }
    @catch (__unused NSException *e) { }
    if (!launched) {
        [outFH closeFile]; [errFH closeFile];
        [fm removeItemAtPath:outPath error:NULL];
        [fm removeItemAtPath:errPath error:NULL];
        r[@"elapsed"] = @(-[t0 timeIntervalSinceNow]);
        r[@"reason"] = @"Qoder 子进程启动失败（node 不可执行）";
        return r;
    }
    // 父进程的写端不再需要，提前关闭避免 fd 占用；子进程已 dup 自己的 fd。
    [outFH closeFile]; [errFH closeFile];

    BOOL timedOut = NO;
    long w = dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    if (w != 0) {
        timedOut = YES;
        if (task.running) [task terminate];
        if (dispatch_semaphore_wait(sem,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC))) != 0) {
            kill((pid_t)task.processIdentifier, SIGKILL);
            dispatch_semaphore_wait(sem,
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)));
        }
    }
    NSData *out = [NSData dataWithContentsOfFile:outPath] ?: [NSData data];
    NSData *err = [NSData dataWithContentsOfFile:errPath] ?: [NSData data];
    NSString *errStr = err.length ?
        ([[NSString alloc] initWithData:err encoding:NSUTF8StringEncoding] ?: @"") : @"";
    id json = out.length ? [NSJSONSerialization JSONObjectWithData:out options:0 error:NULL] : nil;

    r[@"launchFailed"] = @NO;
    r[@"timedOut"] = @(timedOut);
    r[@"status"] = @(exitStatus);
    r[@"out"] = out;
    r[@"stderr"] = QIQoderTrim(errStr, 240);
    r[@"elapsed"] = @(-[t0 timeIntervalSinceNow]);
    r[@"jsonValid"] = @([json isKindOfClass:NSDictionary.class]);
    BOOL transient = NO;
    r[@"reason"] = QIQoderFailureReason(r, &transient) ?: @"";
    r[@"transient"] = @(transient);
    [fm removeItemAtPath:outPath error:NULL];
    [fm removeItemAtPath:errPath error:NULL];
    return r;
}

/// v1.7.1：极小的滚动诊断日志（放在系统临时目录，不进用户资料库、不触碰 TCC）。
/// 每轮 Qoder 取数最多两行，超过 64KB 自动保留尾部 32KB，长期运行不会膨胀。
static void QIQoderDiag(NSDictionary *r, NSString *phase) {
    NSString *path = [NSTemporaryDirectory()
                      stringByAppendingPathComponent:@"quota-island-qoder.log"];
    NSFileManager *fm = NSFileManager.defaultManager;
    unsigned long long size = [[fm attributesOfItemAtPath:path error:NULL][NSFileSize]
                               unsignedLongLongValue];
    if (size > 64 * 1024) {
        NSData *old = [NSData dataWithContentsOfFile:path];
        if (old.length > 32 * 1024)
            [[old subdataWithRange:NSMakeRange(old.length - 32 * 1024, 32 * 1024)]
                writeToFile:path atomically:NO];
    }
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"MM-dd HH:mm:ss";
    NSString *line = [NSString stringWithFormat:
        @"%@ %-5s status=%d out=%luB timedOut=%d %.2fs %@\n",
        [f stringFromDate:[NSDate date]], phase.UTF8String ?: "",
        [r[@"status"] intValue], (unsigned long)[(NSData *)r[@"out"] length],
        QIBoolValue(r[@"timedOut"]), QIDouble(r[@"elapsed"]),
        QIQoderTrim(r[@"reason"] ?: @"OK", 120)];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [line writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:NULL];
    } else {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

static NSString *QIBillingHost(BOOL international) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *key = international ? @"QI.wbHost.intl.v1" : @"QI.wbHost.cn.v1";
    NSString *saved = [ud stringForKey:key];
    if (saved.length) return saved;
    return international ? @"https://www.workbuddy.ai" : @"https://www.workbuddy.cn";
}

#pragma mark - Cursor: local session + keychain + Connect API

/// v1.5.2：授权结果必须跨 App 重启保留。
/// 存的是 Cursor 本地加密主密钥（Electron safeStorage 的钥匙串密码），
/// 只能解本机 state.vscdb 里的密文；不是账号密码、不是 Bearer token。
/// 单独用 0600 文件而非钥匙串：ad-hoc 签名每次编译都变，钥匙串条目的 ACL
/// 会失效并在静默读取时弹 SecurityAgent，反而回到「每次重启都要点」的老问题。
static NSString *QICursorKeyPath(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:
                     @"Library/Application Support/QuotaIsland"];
    return [dir stringByAppendingPathComponent:@"cursor-storage-key"];
}

static NSData *QICursorPasswordCache = nil;

/// v1.7.2：该全局既被 _queue 上的刷新读/写，也被主线程的状态查询与
/// 「清除 Cursor 授权」写。nonatomic strong 全局并发 assign 会 over-release，
/// 用一个专用锁把全部读写收敛（不用 @synchronized(self)，避免与刷新队列互锁）。
static NSObject *QICursorCacheLock(void) {
    static NSObject *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

/// 静默读取：内存 → 本 App 自己写的 0600 文件。绝不发起任何钥匙串查询。
static NSData *_Nullable QICursorCachedPassword(void) {
    @synchronized (QICursorCacheLock()) {
        if (QICursorPasswordCache.length) return QICursorPasswordCache;
        NSData *saved = [NSData dataWithContentsOfFile:QICursorKeyPath()];
        if (saved.length) QICursorPasswordCache = [saved copy];
        return QICursorPasswordCache;
    }
}

static void QICursorRememberPassword(NSData *data) {
    @synchronized (QICursorCacheLock()) { QICursorPasswordCache = [data copy]; }
}

static void QICursorPersistPassword(NSData *data) {
    if (!data.length) return;
    NSString *path = QICursorKeyPath();
    [NSFileManager.defaultManager createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                          withIntermediateDirectories:YES attributes:nil error:nil];
    if ([data writeToFile:path options:NSDataWritingAtomic error:nil]) {
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600}
                                       ofItemAtPath:path error:nil];
    }
    QICursorRememberPassword(data);
}

static void QICursorForgetPassword(void) {
    @synchronized (QICursorCacheLock()) { QICursorPasswordCache = nil; }
    [NSFileManager.defaultManager removeItemAtPath:QICursorKeyPath() error:nil];
}

static NSData *_Nullable QICursorKeychainPassword(BOOL allowQuery) {
    NSData *hit = QICursorCachedPassword();
    if (hit.length) return hit;
    if (!allowQuery) return nil;   // 静默路径：宁可显示「数据不可用」，绝不弹窗
    NSDictionary *q = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"Cursor Safe Storage",
        (__bridge id)kSecAttrAccount: @"Cursor Key",
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
    };
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &result) == errSecSuccess && result) {
        NSData *d = CFBridgingRelease(result);
        QICursorPersistPassword(d);   // 一次授权，之后重启自动复用，永不再查别的 App 的钥匙串
        return d;
    } else if (result) {
        CFRelease(result);
    }
    return nil;
}

static NSString *_Nullable QIRevealCursorToken(NSString *stored, BOOL allowQuery) {
    static NSString *prefix = @"cursor-safe-storage:v1:";
    if (![stored hasPrefix:prefix]) return stored;   // 旧版明文 JWT
    NSData *password = QICursorKeychainPassword(allowQuery);
    if (!password.length) return nil;
    NSData *blob = [[NSData alloc] initWithBase64EncodedString:[stored substringFromIndex:prefix.length] options:0];
    if (blob.length < 19 || memcmp(blob.bytes, "v10", 3) != 0) return nil;
    NSData *cipher = [blob subdataWithRange:NSMakeRange(3, blob.length - 3)];
    uint8_t key[16];
    if (CCKeyDerivationPBKDF(kCCPBKDF2, password.bytes, password.length,
                             (const uint8_t *)"saltysalt", 9, kCCPRFHmacAlgSHA1,
                             1003, key, sizeof(key)) != kCCSuccess) return nil;
    uint8_t iv[16]; memset(iv, ' ', sizeof(iv));
    NSMutableData *plain = [NSMutableData dataWithLength:cipher.length + kCCBlockSizeAES128];
    size_t moved = 0;
    if (CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding, key, sizeof(key), iv,
                cipher.bytes, cipher.length, plain.mutableBytes, plain.length, &moved) != kCCSuccess) return nil;
    plain.length = moved;
    return [[NSString alloc] initWithData:plain encoding:NSUTF8StringEncoding];
}

static NSString *_Nullable QICursorStoredToken(NSString *key) {
    NSString *dbPath = [NSHomeDirectory() stringByAppendingPathComponent:
                        @"Library/Application Support/Cursor/User/globalStorage/state.vscdb"];
    sqlite3 *db = NULL;
    // v1.7.2：sqlite 契约规定 open 失败时也可能已分配句柄，必须 close 释放。
    // 客户端数据库不存在 / 被锁 / 无读权限是常态，旧版每轮刷新泄漏一个连接与 fd。
    if (sqlite3_open_v2(dbPath.UTF8String, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return nil;
    }
    sqlite3_stmt *stmt = NULL;
    NSString *val = nil;
    if (sqlite3_prepare_v2(db, "SELECT value FROM ItemTable WHERE key=? LIMIT 1;", -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, key.UTF8String, -1, SQLITE_TRANSIENT);
        if (sqlite3_step(stmt) == SQLITE_ROW) {
            const unsigned char *c = sqlite3_column_text(stmt, 0);
            if (c) val = @((const char *)c);
        }
        sqlite3_finalize(stmt);
    }
    sqlite3_close(db);
    return val.length ? val : nil;
}

static NSDictionary *_Nullable QICursorPeriod(NSString *token, NSError **error) {
    NSURL *url = [NSURL URLWithString:
                  @"https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:12];
    req.HTTPMethod = @"POST";
    [req setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"1" forHTTPHeaderField:@"Connect-Protocol-Version"];
    req.HTTPBody = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.connectionProxyDictionary = @{(__bridge id)kCFNetworkProxiesHTTPEnable: @NO};
    cfg.URLCache = nil;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *outData = nil; __block NSHTTPURLResponse *resp = nil; __block NSError *netErr = nil;
    [[session dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        outData = d; resp = (NSHTTPURLResponse *)r; netErr = e;
        dispatch_semaphore_signal(sem);
    }] resume];
    long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 13 * NSEC_PER_SEC));
    [session invalidateAndCancel];
    // v1.7.2：超时后不再读 outData / resp / netErr —— 回调块可能仍在线程池里写
    // 这三个槽位，直接读属于数据竞争（能撞出 objc_storeStrong 释放竞态）。
    if (waited != 0) {
        if (error) *error = [NSError errorWithDomain:@"QICursor" code:-1001
            userInfo:@{NSLocalizedDescriptionKey: @"Cursor 接口超时（13 秒无响应）"}];
        return nil;
    }
    if (netErr || resp.statusCode != 200 || !outData) {
        // 把真实网络错误（超时 / 无法连接 / DNS 失败等）拼进文案，不再只有「HTTP 0」。
        long code = (long)(resp.statusCode ?: 0);
        NSString *detail;
        if (netErr) {
            NSString *netMsg = netErr.localizedDescription ?: @"未知网络错误";
            if (netMsg.length > 160) netMsg = [netMsg substringToIndex:160];
            // v1.7.5：带上 NSURLErrorDomain 的真实错误码（-1009 断网 / -1001
            // 超时 / -1004 连不上 / -1200 TLS），用户能一眼分辨是网络问题
            // 还是服务端问题，不再只有一句笼统的「HTTP 0 · 未能完成操作」。
            detail = [NSString stringWithFormat:@"Cursor 接口网络错误(%ld) · %@",
                      (long)netErr.code, netMsg];
        } else {
            detail = [NSString stringWithFormat:@"Cursor 接口 HTTP %ld", code];
        }
        if (error) *error = [NSError errorWithDomain:@"QICursor" code:(resp.statusCode ?: -1)
            userInfo:@{NSLocalizedDescriptionKey: detail}];
        return nil;
    }
    id json = [NSJSONSerialization JSONObjectWithData:outData options:0 error:error];
    return [json isKindOfClass:NSDictionary.class] ? json : nil;
}

#pragma mark - Store

@interface QIStore () {
    NSMutableDictionary<NSString *, QIProvider *> *_byId;
    NSMutableArray<NSString *> *_order;
    NSMutableSet<NSString *> *_enabled;
    dispatch_queue_t _queue;
    NSDate *_lastQoder;
    BOOL _qoderWebFailed;          // 上轮官网逐包效期通道是否失败（决定下一轮节流间隔）
    NSDate *_cachedQoderNearest;   // 上次官网成功取到的「最近到期日」，静态事实，仅降级时沿用并标注
    NSDate *_cachedQoderWebAt;     // 上次官网成功时刻，用于标注「沿用」
    NSUInteger _qoderRetryLeft;    // 剩余短重试次数（每个失败窗口最多 3 次）
    BOOL _qoderRetryPending;       // 已挂上一次性短重试，避免同一窗口重复挂
    NSDate *_lastTrae;             // v1.6.7：TRAE CN 取数节流（与主刷新间隔对齐）
    NSDate *_lastQuWork;           // v1.7.0：QuWork 取数节流（文档建议 5~15 分钟一次）
    NSDate *_lastMiniMax;          // v1.8.1：MiniMax 取数节流（文档建议 ≥1 分钟一次）
    NSDate *_lastMonkeyCode;       // v1.8.4：MonkeyCode 取数节流（余额实时消耗，≥1 分钟一次）
    NSDate *_lastQoderIntl;        // v1.8.5：Qoder 国际版取数节流（SDK 子进程约 3.3s，≥1 分钟一次）
    NSDate *_cachedQoderIntlNearest; // v1.8.7：官网逐包最近到期日（静态事实，兜底时沿用并标注）
    NSDate *_cachedQoderIntlReset;   // v1.8.10：官网套餐刷新日（静态事实，兜底 dims 沿用）
    NSDate *_cachedQoderIntlWebAt;   // v1.8.7：官网成功取数时刻
    NSDate *_lastTeleAgent;          // v1.9.0：TeleAgent 取数节流（60 秒下限）
}
@property (atomic, copy, readwrite) NSArray<QIProvider *> *providers;
@property (atomic, strong, readwrite) NSDate *lastSync;
@property (atomic, copy, readwrite) NSString *statusLine;
@property (atomic, assign, readwrite) BOOL refreshing;
@property (atomic, strong, readwrite) QIRefreshReport *lastReport;
@property (nonatomic, assign) BOOL cursorAuthorized;

- (void)performRefreshWithCursorAuth:(BOOL)forceCursor forceAll:(BOOL)forceAll;
- (void)applyWorkBuddyForId:(NSString *)identifier endpoint:(NSString *)rel
                      label:(NSString *)label international:(BOOL)intl;
- (nullable NSDictionary *)fetchBillingPath:(NSString *)path body:(NSDictionary *)body
                               endpointFile:(NSString *)ep useDirect:(BOOL)useDirect
                                       host:(NSString *)host token:(NSString *)token uid:(NSString *)uid;
- (QIExpiryInfo *)expiryInfoForEndpoint:(NSString *)ep packageCodes:(NSArray<NSString *> *)codes
                              useDirect:(BOOL)useDirect host:(NSString *)host
                                 token:(NSString *)token uid:(NSString *)uid
                          totalCredits:(double)totalCredits;
- (BOOL)applyQoder;   // 返回逐包效期通道是否成功，供节流策略判定
- (BOOL)applyTrae;    // v1.6.7：TRAE CN 积分；返回本次取数是否成功
- (BOOL)applyQuWork;  // v1.7.0：QuWork 积分；返回本次取数是否成功
- (BOOL)applyMiniMax; // v1.8.1：MiniMax 积分；返回本次取数是否成功
- (BOOL)applyMonkeyCode; // v1.8.4：MonkeyCode 积分；返回本次取数是否成功
- (BOOL)applyQoderIntl;  // v1.8.5：Qoder 国际版积分；返回本次取数是否成功
- (BOOL)applyTeleAgent;  // v1.9.0：TeleAgent 积分；返回本次取数是否成功
- (void)applyCursorForce:(BOOL)force allowKeychain:(BOOL)allowKeychain;
@end

@implementation QIStore

+ (instancetype)shared {
    static QIStore *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [QIStore new]; });
    return s;
}

+ (NSDictionary<NSString *, id> *)probeQoderRunWithScript:(NSString *)script
                                                     node:(NSString *)node
                                                  timeout:(NSTimeInterval)timeout {
    NSString *n = node.length ? node : (QIResolveNodePath() ?: @"");
    return QIQoderRunTask(n, script, timeout > 0 ? timeout : 30.0);
}

+ (NSString *)qoderDiagnosticLogPath {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"quota-island-qoder.log"];
}

- (NSDictionary<NSString *, id> *)probeApplyQoderWithScript:(NSString *)script {
    setenv("QI_TEST_QODER_SCRIPT", script.fileSystemRepresentation, 1);
    (void)[self applyQoder];
    unsetenv("QI_TEST_QODER_SCRIPT");
    QIProvider *p = _byId[@"qoder"];
    return @{ @"state": @(p.state), @"value": p.value ?: @"",
              @"caption": p.caption ?: @"", @"note": p.note ?: @"" };
}

/// v1.7.2：把文件内的 failure 标记函数暴露给自检，验证残留字段清理。
+ (void)probeMarkUnavailable:(QIProvider *)provider reason:(NSString *)reason {
    if (provider) QIMarkUnavailable(provider, reason);
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("local.quota-island.refresh", DISPATCH_QUEUE_SERIAL);
        _byId = [NSMutableDictionary dictionary];
        _enabled = [NSMutableSet set];
        _lastSync = [NSDate distantPast];
        _statusLine = @"等待首次服务端同步";
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        _cursorAuthorized = [ud boolForKey:@"QI.cursorAuthorized.v1"];

        NSArray *defs = @[
            @[@"cursor", @"Cursor", @"用量", @"Cursor Models 已用"],
            @[@"workbuddy", @"WorkBuddy", @"国内", @"剩余积分 · 历史累计额度"],
            @[@"wb-intl", @"WorkBuddy AI", @"国际", @"剩余积分"],
            @[@"qoder", @"Qoder CN", @"国内", @"剩余 Credits"],
            @[@"trae", @"TRAE CN", @"国内", @"剩余积分"],   // v1.6.7：第 5 源，横滑露出
            @[@"quwork", @"QuWork", @"国内", @"总积分 · 永久积分"], // v1.7.0：第 6 源
            @[@"minimax", @"MiniMax", @"国内", @"剩余积分 · 付费 + 免费"], // v1.8.1：第 7 源
            @[@"monkeycode", @"MonkeyCode", @"国内", @"剩余积分 · 积分余额"], // v1.8.4：第 8 源
            @[@"qoder-intl", @"Qoder 国际", @"国际", @"套餐内 + 资源包 · 可用 Credits"], // v1.8.5：第 9 源
            @[@"teleagent", @"TeleAgent", @"国内", @"积分余额 · 逐包到期"], // v1.9.0：第 10 源
        ];
        for (NSArray *d in defs) {
            QIProvider *p = [QIProvider withId:d[0] name:d[1]];
            p.badge = d[2]; p.caption = d[3];
            _byId[d[0]] = p;
            [_enabled addObject:d[0]];
        }
        _byId[@"cursor"].unit = @"%";
        _byId[@"cursor"].plan = @"用量百分比制";
        _byId[@"cursor"].detail = @"state.vscdb → 钥匙串 → api2.cursor.sh";
        _byId[@"workbuddy"].unit = @"积分";
        _byId[@"workbuddy"].plan = @"体验版 · 积分余额";
        _byId[@"workbuddy"].detail = @"本机会话凭据 → workbuddy.cn 服务端直连";
        _byId[@"wb-intl"].unit = @"积分";
        _byId[@"wb-intl"].plan = @"Free · 积分余额";
        _byId[@"wb-intl"].detail = @"本机会话凭据 → workbuddy.ai 服务端直连";
        _byId[@"qoder"].unit = @"Credits";
        _byId[@"qoder"].plan = @"资源包";
        _byId[@"qoder"].detail = @"qoderclicn · 官方 Agent SDK";
        _byId[@"trae"].unit = @"积分";
        _byId[@"trae"].plan = @"积分计费 · 逐包到期";
        _byId[@"trae"].detail = @"Chrome 会话 Cookie → api.trae.cn 只读接口";
        _byId[@"quwork"].unit = @"积分";
        _byId[@"quwork"].plan = @"永久 / 限时积分";
        _byId[@"quwork"].detail = @"本机 auth_session → llm.rrzu.com 只读接口";
        _byId[@"minimax"].unit = @"积分";
        _byId[@"minimax"].plan = @"付费 / 免费积分";
        _byId[@"minimax"].detail = @"本机 auth.json → agent.minimax.cn · OAuth 自动续期";
        _byId[@"monkeycode"].unit = @"积分";
        _byId[@"monkeycode"].plan = @"积分余额 · 毫积分换算";
        _byId[@"monkeycode"].detail = @"本机明文 Cookie → monkeycode-ai.com 只读接口";
        _byId[@"qoder-intl"].unit = @"Credits";
        _byId[@"qoder-intl"].plan = @"套餐内 + 资源包";
        _byId[@"qoder-intl"].detail = @"qoder.com 官网 big_model_credits · 逐包只读";
        _byId[@"teleagent"].unit = @"积分";
        _byId[@"teleagent"].plan = @"免费版 · 积分余额";
        _byId[@"teleagent"].detail = @"本机 Cookie → agent.teleai.com.cn · 逐包只读";

        // 顺序：UserDefaults 读回后去重、去未知、补齐。
        // v1.7.0：quwork 追加在末尾，是横滑第 3 页才能看到的第 6 栏。
        NSArray *saved = [ud arrayForKey:QIOrderKey];
        NSMutableArray *order = [NSMutableArray array];
        for (id x in saved) if ([x isKindOfClass:NSString.class] && _byId[x] && ![order containsObject:x]) [order addObject:x];
        for (NSString *k in @[@"cursor", @"workbuddy", @"wb-intl", @"qoder", @"trae", @"quwork", @"minimax", @"monkeycode", @"qoder-intl", @"teleagent"])
            if (![order containsObject:k]) [order addObject:k];
        _order = order;
        NSArray *off = [ud arrayForKey:QIEnabledKey];
        if (off) {
            [_enabled removeAllObjects]; [_enabled addObjectsFromArray:off];
            // v1.6.7 一次性迁移：老版本保存的启用列表里没有 trae，补上让新源默认可见。
            // 打标记后，用户之后在设置里主动禁用 trae 会被正常保存，绝不反复加回。
            if (![ud boolForKey:@"QI.traeMigrated.v1"]) {
                [_enabled addObject:@"trae"];
                [ud setObject:_enabled.allObjects forKey:QIEnabledKey];
                [ud setBool:YES forKey:@"QI.traeMigrated.v1"];
            }
            // v1.7.0 同理：第 6 源 QuWork 对老用户默认可见，只补一次。
            if (![ud boolForKey:@"QI.quworkMigrated.v1"]) {
                [_enabled addObject:@"quwork"];
                [ud setObject:_enabled.allObjects forKey:QIEnabledKey];
                [ud setBool:YES forKey:@"QI.quworkMigrated.v1"];
            }
            // v1.8.1：第 7 源 MiniMax 对老用户默认可见，只补一次。
            if (![ud boolForKey:@"QI.minimaxMigrated.v1"]) {
                [_enabled addObject:@"minimax"];
                [ud setObject:_enabled.allObjects forKey:QIEnabledKey];
                [ud setBool:YES forKey:@"QI.minimaxMigrated.v1"];
            }
            // v1.8.4：第 8 源 MonkeyCode 对老用户默认可见，只补一次。
            if (![ud boolForKey:@"QI.monkeycodeMigrated.v1"]) {
                [_enabled addObject:@"monkeycode"];
                [ud setObject:_enabled.allObjects forKey:QIEnabledKey];
                [ud setBool:YES forKey:@"QI.monkeycodeMigrated.v1"];
            }
            // v1.8.5：第 9 源 Qoder 国际版对老用户默认可见，只补一次。
            if (![ud boolForKey:@"QI.qoderIntlMigrated.v1"]) {
                [_enabled addObject:@"qoder-intl"];
                [ud setObject:_enabled.allObjects forKey:QIEnabledKey];
                [ud setBool:YES forKey:@"QI.qoderIntlMigrated.v1"];
            }
            // v1.9.0：第 10 源 TeleAgent 对老用户默认可见，只补一次。
            if (![ud boolForKey:@"QI.teleAgentMigrated.v1"]) {
                [_enabled addObject:@"teleagent"];
                [ud setObject:_enabled.allObjects forKey:QIEnabledKey];
                [ud setBool:YES forKey:@"QI.teleAgentMigrated.v1"];
            }
        }

        QIMarkUnavailable(_byId[@"cursor"], self.cursorAuthorized ? @"等待下次同步" : @"等待钥匙串授权");
        // v1.5.4：4 源列宽收到 187pt，标签区约 82pt，官方长字段名会被
        // 截成「Cursor Models...」。完整语义保留在 caption 行，维度用短标签。
        _byId[@"cursor"].dims = @[@[@"Cursor 已用", @"—"], @[@"Other 已用", @"—"],
                                   @[@"周期重置", @"—"], @[@"会员档位", @"—"]];
        for (NSString *k in @[@"workbuddy", @"wb-intl", @"qoder", @"trae", @"quwork", @"minimax", @"monkeycode", @"qoder-intl", @"teleagent"]) {
            _byId[k].dims = @[@[@"—", @"—"], @[@"—", @"—"], @[@"—", @"—"], @[@"—", @"—"]];
        }
        // v1.6.8：TRAE 首帧占位也用最终标签，避免启动瞬间四行都是「—」显得更乱。
        _byId[@"trae"].dims = @[@[@"下次到期", @"—"], @[@"剩余 / 总量", @"—"],
                                @[@"会员档位", @"—"], @[@"30天内到期", @"—"]];
        // v1.7.0：QuWork 首帧同样用最终标签。文档明确它没有积分包明细、
        // 没有具体到期日期、没有总量上限，所以四行是真实字段而非套用别人的口径。
        _byId[@"quwork"].dims = @[@[@"下次到期", @"—"], @[@"永久积分", @"—"],
                                  @[@"会员档位", @"—"], @[@"连续签到", @"—"]];
        // v1.8.1：MiniMax 首帧最终标签。维度全部来自文档确认的真实字段：
        // 逐笔最近到期 / 付费积分 / 免费积分 / 今日签到。
        _byId[@"minimax"].dims = @[@[@"下次到期", @"—"], @[@"付费积分", @"—"],
                                   @[@"免费积分", @"—"], @[@"今日签到", @"—"]];
        // v1.8.4：MonkeyCode 首帧最终标签。四行均来自文档确认的真实字段：
        // 今日签到 / 每日 Token / 会员档位 / 账号。无逐笔到期概念（流水不闭合）。
        _byId[@"monkeycode"].dims = @[@[@"今日签到", @"—"], @[@"每日 Token", @"—"],
                                      @[@"会员档位", @"—"], @[@"账号", @"—"]];
        // v1.8.5：Qoder 国际版首帧最终标签。四行均来自官方 UsageInfo 确认字段：
        // 套餐内剩余 / 资源包剩余 / 套餐刷新日 / 总体已用；无逐包到期（SDK 不返回逐包明细）。
        // v1.8.8 起官网成功分支第 2 行是「套餐刷新」；v1.8.10 首帧同步该标签，
        // 避免启动瞬间与首次刷新后文案跳变（下次到期 / 套餐刷新 / 套餐内 / 资源包）。
        _byId[@"qoder-intl"].dims = @[@[@"下次到期", @"—"], @[@"套餐刷新", @"—"],
                                      @[@"套餐内剩余", @"—"], @[@"资源包剩余", @"—"]];
        // v1.9.0：TeleAgent 首帧最终标签，与 applyTeleAgent 成功分支一致。
        // 四行均来自主接口 / 明细接口确认字段，usage_percent 是剩余%，口径已反转。
        _byId[@"teleagent"].dims = @[@[@"下次到期", @"—"], @[@"30天将失效", @"—"],
                                     @[@"已用比例", @"—"], @[@"有效积分包", @"—"]];
        // v1.5：不再预填离线快照。启动瞬间一律显示「等待首次服务端同步」，
        // 旧值绝不冒充当前余额。
        [self rebuildSnapshot];
    }
    return self;
}

- (void)rebuildSnapshot {
    NSMutableArray *a = [NSMutableArray arrayWithCapacity:_order.count];
    for (NSString *k in _order) if (_byId[k]) [a addObject:[_byId[k] copy]];
    self.providers = a;
}

- (NSArray<QIProvider *> *)activeProviders {
    NSMutableArray *a = [NSMutableArray array];
    for (QIProvider *p in self.providers) if ([_enabled containsObject:p.identifier]) [a addObject:p];
    return a;
}

- (BOOL)isEnabled:(NSString *)identifier { return [_enabled containsObject:identifier]; }

- (void)setEnabled:(BOOL)enabled forIdentifier:(NSString *)identifier {
    if (enabled) [_enabled addObject:identifier]; else [_enabled removeObject:identifier];
    [NSUserDefaults.standardUserDefaults setObject:_enabled.allObjects forKey:QIEnabledKey];
    [self rebuildSnapshot];
}

- (void)moveFromIndex:(NSUInteger)from toIndex:(NSUInteger)to {
    NSArray<QIProvider *> *active = self.activeProviders;
    if (from >= active.count || to > active.count) return;
    NSMutableArray *ids = [NSMutableArray array];
    for (QIProvider *p in active) [ids addObject:p.identifier];
    NSString *moved = ids[from];
    [ids removeObjectAtIndex:from];
    NSUInteger dest = to > from ? to - 1 : to;
    if (dest > ids.count) dest = ids.count;
    [ids insertObject:moved atIndex:dest];
    // 只替换启用槽位，被禁用的来源保留原槽位
    NSUInteger k = 0;
    NSMutableArray *next = [NSMutableArray arrayWithArray:_order];
    for (NSUInteger i = 0; i < next.count; i++) {
        if ([_enabled containsObject:next[i]] && k < ids.count) next[i] = ids[k++];
    }
    _order = next;
    [NSUserDefaults.standardUserDefaults setObject:_order forKey:QIOrderKey];
    [self rebuildSnapshot];
}

- (NSTimeInterval)refreshInterval {
    NSTimeInterval v = [NSUserDefaults.standardUserDefaults doubleForKey:QIIntervalKey];
    return v > 0 ? v : QIRefreshDefault;
}
- (void)setRefreshInterval:(NSTimeInterval)seconds {
    [NSUserDefaults.standardUserDefaults setDouble:seconds forKey:QIIntervalKey];
}

- (NSString *)credentialStatusText { return [QIWBCredentials.shared statusText]; }

#pragma mark - Cursor authorization status (v1.5.2)

- (NSString *)cursorAuthorizationStatusText {
    if (QICursorCachedPassword().length)
        return @"已授权 · 本机已记住，重启 / 重编译后无需再点";
    if ([QIKeychain hasManualTokenForSlot:@"QI_CURSOR_TOKEN"])
        return @"使用手动令牌 · 本机钥匙串";
    return @"未授权 · 需点一次「授权 Cursor 并刷新」";
}

- (BOOL)cursorAuthorizationPersisted { return QICursorCachedPassword().length > 0; }

/// 用户主动撤销：清内存 + 删 0600 文件 + 清偏好标记，并把该列标为数据不可用。
- (void)clearCursorAuthorization {
    QICursorForgetPassword();
    self.cursorAuthorized = NO;
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"QI.cursorAuthorized.v1"];
    QIMarkUnavailable(_byId[@"cursor"], @"数据不可用 · 请在设置授权 Cursor");
    [self rebuildSnapshot];
}

/// QI_PROBE=cursorauth：尝试「零弹窗」恢复主密钥。
/// 临时禁止钥匙串交互：若系统 ACL 已放行则静默成功并落盘；否则立即失败，
/// 绝不把 SecurityAgent 窗口弹到用户桌面上。
- (BOOL)probeCaptureCursorKey {
    if (QICursorCachedPassword().length) return YES;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    SecKeychainSetUserInteractionAllowed(false);
    NSData *d = QICursorKeychainPassword(YES);
    SecKeychainSetUserInteractionAllowed(true);
#pragma clang diagnostic pop
    return d.length > 0;
}

/// 自检：验证「写入 → 清空内存 → 从 0600 文件读回」这条跨重启链路，并还原现场。
- (BOOL)probeCursorKeyPersistenceRoundTrip {
    uint8_t bytes[32]; arc4random_buf(bytes, sizeof(bytes));
    NSData *expected = [NSData dataWithBytes:bytes length:sizeof(bytes)];
    NSString *path = QICursorKeyPath();
    NSData *original = [NSData dataWithContentsOfFile:path];
    QICursorForgetPassword();
    QICursorPersistPassword(expected);
    QICursorPasswordCache = nil;                 // 模拟 App 重启
    NSData *got = QICursorCachedPassword();
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    BOOL modeOK = ([attrs[NSFilePosixPermissions] unsignedLongValue] & 0777) == 0600;
    BOOL ok = [got isEqualToData:expected] && modeOK;
    QICursorPasswordCache = nil;                 // 还原
    if (original.length) {
        [original writeToFile:path options:NSDataWritingAtomic error:nil];
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600}
                                       ofItemAtPath:path error:nil];
    } else {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    }
    return ok;
}

- (void)reimportCredentialsWithCompletion:(void (^)(NSString *status))completion {
    [QIWBCredentials.shared invalidate];
    [self refreshAllWithCompletion:^{
        if (completion) completion([QIWBCredentials.shared statusText]);
    }];
}

#pragma mark Refresh

- (void)refreshAllWithCompletion:(void (^)(void))completion {
    [self refreshWithCursorAuth:NO completion:completion];
}

- (void)authorizeCursorWithCompletion:(void (^)(BOOL, NSString *))completion {
    [self refreshWithCursorAuth:YES completion:^{
        QIProvider *p = self->_byId[@"cursor"];
        BOOL ok = p.state != QIStateUnavailable && p.value.length > 0;
        NSString *msg;
        if (ok) msg = @"Cursor 已授权并记住 · 重启后无需再点";
        else if ([self cursorAuthorizationPersisted])
            msg = @"已记住钥匙串授权，但 Cursor 接口本次未返回数据，将自动重试";
        else msg = @"未获得钥匙串授权，可在设置里改用手动令牌";
        if (completion) completion(ok, msg);
    }];
}

/// 同步刷新：供自检 / 离屏渲染模式使用，回调不走主队列（未 run NSApplication 时主队列不派发）。
- (void)refreshAllBlocking {
    if (self.refreshing) return;
    self.refreshing = YES;
    dispatch_sync(_queue, ^{
        [self performRefreshWithCursorAuth:NO forceAll:NO];
        self.refreshing = NO;
    });
}

- (void)refreshWithCursorAuth:(BOOL)forceCursor completion:(void (^)(void))completion {
    if (self.refreshing) { if (completion) completion(); return; }
    self.refreshing = YES;
    __weak QIStore *weak = self;
    dispatch_async(_queue, ^{
        QIStore *s = weak;
        if (!s) return;
        [s performRefreshWithCursorAuth:forceCursor forceAll:NO];
        s.refreshing = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(); });
    });
}

/// 刷新主体，始终在 _queue 上执行。
/// v1.5 取数优先级：本机会话凭据 → 直连服务端接口（跨设备实时）
///            → 客户端恰好在运行时的本地 IPC（不启动任何 App）
///            → 数据不可用（绝不显示旧值 / 快照）。
/// forceAll：用户点「获取最新值」时跳过 Qoder 的 15 分钟节流，全部来源本次取数。
- (void)performRefreshWithCursorAuth:(BOOL)forceCursor forceAll:(BOOL)forceAll {
    [self applyWorkBuddyForId:@"workbuddy"
                     endpoint:@".workbuddy/wbipc/endpoint.json"
                        label:@"国内" international:NO];
    [self applyWorkBuddyForId:@"wb-intl"
                     endpoint:@".workbuddy-ai/wbipc/endpoint.json"
                        label:@"国际" international:YES];
    // v1.6.6：逐包效期通道失败时缩短节流到 60 秒。官网会话为一次性 7 天会话，
    // 用户在浏览器完成登录即可恢复；失败后若仍按 15 分钟节流，会出现
    // 「Cookie 已续好但看板还锁着」的长时间空窗。成功即恢复 15 分钟，不增加请求量。
    // v1.7.2：走 QIThrottleElapsed，时钟回拨（负值）视为已过期，避免该来源永久不取数。
    BOOL doQoder = forceAll || QIThrottleElapsed(_lastQoder, QIQoderGap(_qoderWebFailed));
    if (doQoder) {
        BOOL wasFailed = _qoderWebFailed;
        BOOL qoderWebOK = [self applyQoder];
        _qoderWebFailed = !qoderWebOK;
        _lastQoder = [NSDate date];
        if (qoderWebOK) {
            _qoderRetryLeft = 0;              // 已恢复，取消待重试窗口
        } else if (!wasFailed || _qoderRetryLeft == 0) {
            // v1.7.1：失败窗口内预算耗尽后，每次主刷新重新发放 3 次短重试。
            // 旧版耗尽后只能等 15 分钟主刷新，用户会长时间看到「数据不可用」。
            // 注意 applyQoder 返回 NO 同时覆盖 SDK/CLI 通道与官网效期通道失败，
            // 因此 Qoder 脚本无输出这类故障同样进入自愈窗口。
            _qoderRetryLeft = 3;
        }
    }

    // v1.6.7：TRAE CN 走浏览器会话 Cookie 的实时接口，文档建议 5~15 分钟一次、
    // 不要高频轮询。这里做 60 秒下限节流：常规刷新间隔（默认 5 分钟）不受影响，
    // 用户连点「获取最新值」也不会在 1 秒内重复打接口；forceAll 时强制取。
    BOOL doTrae = forceAll || QIThrottleElapsed(_lastTrae, 60.0);
    if (doTrae) {
        [self applyTrae];
        _lastTrae = [NSDate date];
    }

    // v1.7.0：QuWork 文档建议 5~15 分钟一次，两次 GET（积分 + 签到状态）。
    // 同样做 60 秒下限节流，常规 5 分钟刷新不受影响，连点刷新也不会重复打接口；
    // forceAll 时强制取。不做令牌续期——那需要改写客户端数据库，超出只读边界。
    BOOL doQuWork = forceAll || QIThrottleElapsed(_lastQuWork, 60.0);
    if (doQuWork) {
        [self applyQuWork];
        _lastQuWork = [NSDate date];
    }

    // v1.8.1：MiniMax 文档建议采样间隔 ≥1 分钟（余额实时消耗，秒级轮询无意义且
    // 白烧额度）。同样做 60 秒下限节流，forceAll 时强制取。凭据每次现读 auth.json，
    // v1.8.11 起令牌到期自动走 OAuth refresh_token 续期（不调业务 renewal 写接口）；
    // 明细/签到是可选维度，失败不致命。
    BOOL doMiniMax = forceAll || QIThrottleElapsed(_lastMiniMax, 60.0);
    if (doMiniMax) {
        [self applyMiniMax];
        _lastMiniMax = [NSDate date];
    }

    // v1.8.4：MonkeyCode 余额会被本机 Agent 实时扣减，秒级轮询无意义；60 秒下限节流，
    // forceAll 时强制取。凭据每次现读明文 Cookie 文件（只读、不缓存、不打印）。
    // 会话 7 天且不续期，401 纯文本即判失效；绝不调用签到/兑换/充值等写接口。
    BOOL doMonkeyCode = forceAll || QIThrottleElapsed(_lastMonkeyCode, 60.0);
    if (doMonkeyCode) {
        [self applyMonkeyCode];
        _lastMonkeyCode = [NSDate date];
    }

    // v1.8.5：Qoder 国际版走官方 Agent SDK 子进程，单次约 3.3s，启动 CLI 有成本。
    // 60 秒下限节流，forceAll 时强制取。helper 每次新建短期会话，不缓存余额、不复用
    // 已失败的 Query； PAT 模式与本地 CLI 登录态隔离，避免查到另一个账号。
    BOOL doQoderIntl = forceAll || QIThrottleElapsed(_lastQoderIntl, 60.0);
    if (doQoderIntl) {
        [self applyQoderIntl];
        _lastQoderIntl = [NSDate date];
    }

    // v1.9.0：TeleAgent 两次 GET（用户中心 + 逐包明细），文档建议 5~15 分钟；
    // 与其余来源一致做 60 秒下限节流，forceAll（用户点「获取最新值」）时强制取。
    BOOL doTeleAgent = forceAll || QIThrottleElapsed(_lastTeleAgent, 60.0);
    if (doTeleAgent) {
        [self applyTeleAgent];
        _lastTeleAgent = [NSDate date];
    }

    BOOL hasManual = [QIKeychain hasManualTokenForSlot:@"QI_CURSOR_TOKEN"];
    // v1.5.2：静默刷新只读本 App 自己持久化的主密钥（0600 文件），绝不查询
    // 「Cursor Safe Storage」——那是别的 App 的钥匙串条目，静默读会弹 SecurityAgent。
    // 只有用户显式点「授权 Cursor 并刷新」时才 allowQuery=YES，成功即落盘，
    // 之后每次刷新都解 state.vscdb 里的最新令牌，自动跟随客户端续期。
    BOOL passwordCached = QICursorCachedPassword().length > 0;
    if (forceCursor || hasManual || passwordCached) {
        [self applyCursorForce:forceCursor allowKeychain:forceCursor];
    } else {
        QIMarkUnavailable(_byId[@"cursor"], @"数据不可用 · 请在设置授权 Cursor");
    }

    [self finishRefresh];
    [self scheduleQoderWebRetry];
}

/// v1.6.6：官网会话失效后的按需短重试。用户在浏览器打开一次 Qoder 网页即可续期，
/// 这里每 60 秒单独重取 Qoder 一次，成功即通知看板重绘并停止，最多 3 次。
/// 不是常驻定时器：只在失败窗口内存在；自检模式（QI_PROBE）不挂，避免干扰回归。
- (void)scheduleQoderWebRetry {
    if (!_qoderWebFailed || _qoderRetryLeft == 0 || _qoderRetryPending) return;
    BOOL probeRetry = (getenv("QI_TEST_QODER_RETRY") != NULL);
    if (getenv("QI_PROBE") && !probeRetry) return;
    _qoderRetryPending = YES;
    NSTimeInterval delay = QIQoderRetryDelay();
    __weak QIStore *weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), _queue, ^{
        QIStore *s = weak;
        if (!s) return;
        s->_qoderRetryPending = NO;
        if (!s->_qoderWebFailed) return;      // 已被常规 / 手动刷新恢复
        if (s.refreshing) {
            // v1.7.1：让位给正在跑的刷新，但不消耗预算、也不让自愈链断掉。
            // 旧版这里直接 return，一次并发就把整条自愈链掐死到下一次主刷新。
            [s scheduleQoderWebRetry];
            return;
        }
        s->_qoderRetryLeft--;
        BOOL ok = [s applyQoder];
        s->_qoderWebFailed = !ok;
        s->_lastQoder = [NSDate date];
        if (ok) s->_qoderRetryLeft = 0;
        [s finishRefresh];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:QIStoreDidRefreshNotification object:s];
        });
        if (!ok) [s scheduleQoderWebRetry];   // 继续同一失败窗口内的下一次
    });
}

/// 收尾：刷新 providers 快照、重算状态行。常规刷新与强制刷新共用。
/// v1.5：不再回写离线快照文件——旧值不再作为展示来源。
- (void)finishRefresh {
    self.lastSync = [NSDate date];
    [self rebuildSnapshot];

    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"HH:mm";
    // v1.8.9：用户不需要「N 项服务端实时 · 每 N 分钟」，页脚只保留最近同步时刻。
    // 不可用来源仍在各列自身显示告警色/备注，不在这个全局行重复。
    self.statusLine = [NSString stringWithFormat:@"%@ 同步", [f stringFromDate:self.lastSync]];
}

/// 「获取最新值」：强制重新导入本机会话凭据，然后直连服务端取本次实时值。
/// v1.5：不再临时启动任何 GUI 客户端，也不再回退离线快照。
- (QIRefreshReport *)performRefreshLatest {
    NSDate *t0 = [NSDate date];
    NSDate *mark = t0;
#define QITM(label) do { if (getenv("QI_DEBUG_TIMING")) { \
        NSDate *now = [NSDate date]; \
        fprintf(stderr, "[latest] %-20s +%.2fs  total=%.2fs\n", label, \
                [now timeIntervalSinceDate:mark], [now timeIntervalSinceDate:t0]); \
        mark = now; } } while (0)
    [QIWBCredentials.shared invalidate];
    QITM("import credentials");
    [self performRefreshWithCursorAuth:NO forceAll:YES];
    QITM("server refresh");

    QIRefreshReport *r = [QIRefreshReport new];
    NSUInteger live = 0, down = 0, cached = 0;
    NSMutableArray<NSString *> *problems = [NSMutableArray array];
    for (QIProvider *p in self.activeProviders) {
        if (p.state == QIStateUnavailable || p.state == QIStatePending) {
            down++;
            [problems addObject:[NSString stringWithFormat:@"%@ 数据不可用", p.name]];
        } else if (p.state == QIStateCached) {
            cached++;
            [problems addObject:[NSString stringWithFormat:@"%@ 未取到新值", p.name]];
        } else {
            live++;
        }
    }
    r.liveCount = live; r.cachedCount = cached; r.downCount = down; r.reusedCount = 0;
    r.allLive = (cached == 0 && down == 0 && live > 0);
    r.didWake = NO;
    r.wokeName = @"";
    r.elapsed = [[NSDate date] timeIntervalSinceDate:t0];

    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"HH:mm:ss";
    NSMutableArray<NSString *> *head = [NSMutableArray array];
    [head addObject:[NSString stringWithFormat:@"%@ 刷新", [f stringFromDate:[NSDate date]]]];
    [head addObject:[NSString stringWithFormat:@"%lu 项服务端实时", (unsigned long)live]];
    if (cached + down) [head addObject:[NSString stringWithFormat:@"%lu 项数据不可用",
                                        (unsigned long)(cached + down)]];
    r.headline = [head componentsJoinedByString:@" · "];

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    if (r.allLive) [lines addObject:@"全部来源均为本次服务端实时值 · 跨设备消耗已计入"];
    else [lines addObject:@"本次未取到实时值的来源不显示旧数据"];
    [lines addObject:@"未启动任何客户端 · 未使用离线快照"];
    if (problems.count) [lines addObject:[problems componentsJoinedByString:@" · "]];
    if ([QIWBCredentials.shared lastError].length)
        [lines addObject:[NSString stringWithFormat:@"凭据：%@", [QIWBCredentials.shared lastError]]];
    if (down) {
        QIProvider *cursor = _byId[@"cursor"];
        if ([_enabled containsObject:@"cursor"] && cursor.state == QIStateUnavailable)
            [lines addObject:@"Cursor：设置中点一次「授权 Cursor 并刷新」即可恢复"];
    }
    r.detail = [lines componentsJoinedByString:@" · "];
    self.lastReport = r;
    return r;
}

- (void)refreshLatestWithCompletion:(void (^)(QIRefreshReport *report))completion {
    if (self.refreshing) {
        QIRefreshReport *r = self.lastReport ?: [QIRefreshReport new];
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(r); });
        return;
    }
    self.refreshing = YES;
    __weak QIStore *weak = self;
    dispatch_async(_queue, ^{
        QIStore *s = weak; if (!s) return;
        QIRefreshReport *report = [s performRefreshLatest];
        s.refreshing = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(report); });
    });
}

/// v1.7.8：失效态的轻量重试入口。只跑 applyTrae，不重导凭据、不碰其他来源，
/// 因此每 15 秒轮询一次也不会给其余 5 个服务端造成任何额外压力。
- (void)refreshTraeWithCompletion:(void (^)(BOOL ok))completion {
    if (self.refreshing) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
        return;
    }
    self.refreshing = YES;
    __weak QIStore *weak = self;
    dispatch_async(_queue, ^{
        QIStore *s = weak;
        BOOL ok = s ? [s applyTrae] : NO;
        s.refreshing = NO;
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(ok); });
    });
}

- (BOOL)refreshTraeBlocking {
    if (self.refreshing) return NO;
    self.refreshing = YES;
    __block BOOL ok = NO;
    dispatch_sync(_queue, ^{
        ok = [self applyTrae];
        self.refreshing = NO;
    });
    return ok;
}

/// v1.8.0：Qoder 登录续期等待器的轻量重试入口。只跑 applyQoder（SDK+官网），
/// 不重导凭据、不碰其他来源，3 秒轮询也不给其余服务端造成额外压力。
- (void)refreshQoderIntlWithCompletion:(void (^)(BOOL ok))completion {
    if (self.refreshing) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
        return;
    }
    self.refreshing = YES;
    __weak QIStore *weak = self;
    dispatch_async(_queue, ^{
        QIStore *s = weak;
        BOOL ok = s ? [s applyQoderIntl] : NO;
        s.refreshing = NO;
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(ok); });
    });
}

- (void)refreshQoderWithCompletion:(void (^)(BOOL ok))completion {
    if (self.refreshing) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
        return;
    }
    self.refreshing = YES;
    __weak QIStore *weak = self;
    dispatch_async(_queue, ^{
        QIStore *s = weak;
        BOOL ok = s ? [s applyQoder] : NO;
        s.refreshing = NO;
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(ok); });
    });
}

- (QIRefreshReport *)refreshLatestBlocking {
    if (self.refreshing) return self.lastReport ?: [QIRefreshReport new];
    self.refreshing = YES;
    __block QIRefreshReport *report = nil;
    dispatch_sync(_queue, ^{
        report = [self performRefreshLatest];
        self.refreshing = NO;
    });
    return report;
}

#pragma mark Adapters

/// 统一走 IPC 或直连，让 cycle 明细查询与 summary 使用同一条通道。
- (nullable NSDictionary *)fetchBillingPath:(NSString *)path
                                       body:(NSDictionary *)body
                               endpointFile:(NSString *)ep
                                  useDirect:(BOOL)useDirect
                                       host:(NSString *)host
                                      token:(NSString *)token
                                        uid:(NSString *)uid {
    if (useDirect)
        return [QIWbIpc fetchPathDirect:path host:host token:token uid:uid body:body error:NULL];
    return [QIWbIpc fetchPath:path endpointFile:ep body:body error:NULL];
}

- (void)applyWorkBuddyForId:(NSString *)identifier
                   endpoint:(NSString *)rel
                      label:(NSString *)label
              international:(BOOL)intl {
    QIProvider *p = _byId[identifier];
    NSString *ep = [NSHomeDirectory() stringByAppendingPathComponent:rel];
    NSString *host = QIBillingHost(intl);

    // L1（主通道）：用本机会话凭据直连服务端。服务端余额反映所有设备的消耗，
    // 与本机 GUI 客户端是否运行、是否登录完全无关。
    QIWBCredential *cred = [QIWBCredentials.shared credentialForInternational:intl];
    NSString *token = cred.token ?: @"";
    NSString *uid   = cred.uid ?: @"";
    BOOL viaDirect = NO;
    NSError *directErr = nil;
    NSDictionary *json = nil;
    if (token.length && uid.length) {
        json = [QIWbIpc fetchSummaryDirectToHost:host token:token uid:uid error:&directErr];
        if (json) viaDirect = YES;
        else [QIWBCredentials.shared invalidate];   // 401 / 网络失败 → 下次强制重导
    }
    // L2：导入器不可用时，若客户端恰好在运行，用它的本地 IPC；不启动任何 App。
    if (!json) {
        json = [QIWbIpc fetchSummaryForEndpointFile:ep error:NULL];
    }
    if (!json) {
        NSString *reason = [NSString stringWithFormat:@"%@服务端查询失败", label];
        NSString *detail = directErr.localizedDescription ?: [QIWBCredentials.shared lastError];
        if (detail.length) reason = [reason stringByAppendingFormat:@" · %@", detail];
        QIMarkUnavailable(p, reason);   // 绝不回退旧值 / 快照
        return;
    }
    // v1.7.2：接口把可选字段写成 null 时，NSNull 既非 nil 也不响应下标/数值选择器。
    // 统一先做类型收敛，缺失字段一律判为「接口无数据」，绝不静默当 0 显示。
    NSDictionary *d = QIDict(json[@"data"]) ?: json;
    if (!QIHasNumber(d[@"TotalCredits"])) {
        QIMarkUnavailable(p, [NSString stringWithFormat:@"%@接口无数据", label]);
        return;
    }
    double totalCredits = QIDouble(d[@"TotalCredits"]);
    double planTotal = 0, planRemain = 0, bonusTotal = 0, bonusRemain = 0, bonusUsed30d = 0;
    for (id rawGroup in QIArray(d[@"CreditGroups"]) ?: @[]) {
        NSDictionary *g = QIDict(rawGroup);
        if (!g) continue;
        NSString *kind = QIStr(g[@"Kind"]) ?: @"";
        if ([kind isEqualToString:@"plan_base"]) {
            planTotal = QIDouble(g[@"CycleTotalCapacity"]); planRemain = QIDouble(g[@"CycleRemainCapacity"]);
        } else if ([kind isEqualToString:@"benefit"]) {
            bonusTotal = QIDouble(g[@"CycleTotalCapacity"]); bonusRemain = QIDouble(g[@"CycleRemainCapacity"]);
            // v1.8.0：本周期（近30天）已用，作为日均消耗分子。服务端字段，不新增请求。
            bonusUsed30d = QIDouble(g[@"CycleUsedCapacity"]);
        }
    }
    double grandTotal = planTotal + bonusTotal;
    p.plan = [NSString stringWithFormat:@"%@ · 积分余额%@",
              QIStr(d[@"SubscriptionPackageName"]) ?: label, viaDirect ? @" · 直连" : @""];
    p.value = QIFormat(totalCredits, 2);
    p.unit = @"积分";
    // v1.8.0：分母是「历史累计发放」，文案如实标注，避免被当成当前可用额度。
    p.caption = [NSString stringWithFormat:@"剩余积分 · 历史累计 %@ 积分", QIFormat(grandTotal, 0)];
    // remainPercent 保留累计口径仅作进度条参考；状态色不再由它决定（见下方 WB 健康度）。
    p.remainPercent = grandTotal > 0 ? MAX(0, MIN(100, totalCredits / grandTotal * 100.0)) : 0;
    p.state = QIStateForRemain(p.remainPercent);   // 占位，取到 expiry 后由 WB 健康度覆盖
    p.note = @"";
    // v1.6.2 方案 G：一次 free-packages 查询即可聚出「最近一笔到期 + 同日逐笔
    // 明细 + 当日失效量 + 30 天滚出构成」。只存事实，三档文案在绘制时按当前时间算。
    p.expiry = [self expiryInfoForEndpoint:ep
                              packageCodes:[self packageCodesFrom:d]
                                 useDirect:viaDirect host:host token:token uid:uid
                              totalCredits:totalCredits];
    // v1.8.0：覆盖占位 state。A=可用天数（余额/近30天日均），C=大额临期损失兜底。
    // 只影响 WorkBuddy 双源；其余来源不调用此函数，口径保持不变。
    p.state = QIStateForWBHealth(totalCredits, bonusUsed30d,
                                 p.expiry.nearest, p.expiry.loss);
    NSDateFormatter *staticFmt = [NSDateFormatter new];
    staticFmt.dateFormat = @"MM-dd HH:mm";
    staticFmt.timeZone = QIBillingTimeZone();
    NSString *cycle = p.expiry.nearest ? [staticFmt stringFromDate:p.expiry.nearest] : @"—";
    p.dims = @[
        @[@"下次到期", cycle],
        @[@"余额 / 历史累计", [NSString stringWithFormat:@"%@ / %@", QIFormat(totalCredits, 2), QIFormat(grandTotal, 0)]],
        @[@"套餐基础", [NSString stringWithFormat:@"%@ / %@", QIFormat(planRemain, 0), QIFormat(planTotal, 0)]],
        @[@"平台奖励", [NSString stringWithFormat:@"%@ / %@", QIFormat(bonusRemain, 2), QIFormat(bonusTotal, 0)]],
    ];
}

- (NSArray<NSString *> *)packageCodesFrom:(NSDictionary *)d {
    NSMutableArray *a = [NSMutableArray array];
    for (id rawPackage in QIArray(d[@"Packages"]) ?: @[]) {
        NSString *c = QIStr(QIDict(rawPackage)[@"PackageCode"]);
        if (c.length) [a addObject:c];
    }
    return a;
}

/// AccountAttributes 是 [{Key,Value}] 数组，摊平成字典方便读 grantSource / grantReason。
static NSDictionary *QIExpiryAttributes(NSDictionary *a) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    NSArray *list = a[@"AccountAttributes"];
    if (![list isKindOfClass:NSArray.class]) return m;
    for (id kv in list) {
        if (![kv isKindOfClass:NSDictionary.class]) continue;
        NSString *k = kv[@"Key"];
        if ([k isKindOfClass:NSString.class]) m[k] = kv[@"Value"] ?: @"";
    }
    return m;
}

/// 来源短名。grantReason 对「成长计划」下的多个渠道都返回同一句话，
/// 要靠 grantSource 才能区分 QQ 渠道；其余按来源/理由归一到 6 字以内。
static NSString *QIExpiryReason(NSDictionary *attrs) {
    NSString *src = [attrs[@"grantSource"] isKindOfClass:NSString.class] ? attrs[@"grantSource"] : @"";
    NSString *reason = [attrs[@"grantReason"] isKindOfClass:NSString.class] ? attrs[@"grantReason"] : @"";
    if ([src containsString:@"QQ"]) return @"QQ 渠道";
    if ([src isEqualToString:@"daily_checkin"]) return @"签到";
    if ([src hasPrefix:@"growth_task"] || [src isEqualToString:@"growth_travel"]) return @"成长计划";
    if ([src hasPrefix:@"deepseek"]) return @"服务补偿";
    if ([src hasPrefix:@"campaign"]) return @"升级奖励";
    if ([src isEqualToString:@"lottery_draw"]) return @"官方活动";
    if ([reason containsString:@"签到"]) return @"签到";
    if ([reason containsString:@"活动"]) return @"官方活动";
    if ([reason containsString:@"补偿"]) return @"服务补偿";
    if (reason.length > 6) return [[reason substringToIndex:5] stringByAppendingString:@"…"];
    if (reason.length) return reason;
    return @"平台奖励";
}

/// v1.6.2 方案 G：把「未来最近一个 MM-dd 到期」升级为完整的逐笔到期事实。
/// 一次 free-packages 查询内完成：未来周期排序 → 最近一笔及其同日逐笔 →
/// 当日失效量 → 30 天内滚出总量与最早日期。不新增接口、不编造日期。
- (QIExpiryInfo *)expiryInfoForEndpoint:(NSString *)ep
                           packageCodes:(NSArray<NSString *> *)codes
                              useDirect:(BOOL)useDirect
                                   host:(NSString *)host
                                  token:(NSString *)token
                                    uid:(NSString *)uid
                           totalCredits:(double)totalCredits {
    QIExpiryInfo *info = [QIExpiryInfo new];
    info.entries = @[];
    info.totalCredits = totalCredits;
    if (!codes.count) return info;
    NSDictionary *r = [self fetchBillingPath:@"/billing/meter/get-user-resource-free-packages"
                                        body:@{@"PackageCodes": codes, @"PageNumber": @1, @"PageSize": @200}
                                endpointFile:ep useDirect:useDirect host:host token:token uid:uid];
    // v1.7.2：r 或 r[@"data"] 为 null / 非字典时，旧版链式下标会抛异常。
    NSArray *accounts = QIArray(QIDict(r[@"data"])[@"Accounts"]);
    if (!accounts.count) return info;

    NSDateFormatter *inFmt = [NSDateFormatter new];
    inFmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    inFmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    inFmt.timeZone = QIBillingTimeZone();
    NSDateFormatter *hmFmt = [NSDateFormatter new];
    hmFmt.dateFormat = @"HH:mm";
    hmFmt.timeZone = QIBillingTimeZone();

    NSDate *now = [NSDate date];
    NSDate *limit = [now dateByAddingTimeInterval:30 * 86400];
    NSMutableArray<NSDictionary *> *future = [NSMutableArray array];
    for (id raw in accounts) {
        if (![raw isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *a = raw;
        NSString *s = a[@"CycleEndTime"];
        if (![s isKindOfClass:NSString.class]) continue;
        NSDate *d = [inFmt dateFromString:s];
        if (!d || [d compare:now] != NSOrderedDescending) continue;
        double remain = QINum(a[@"CycleCapacityRemainPrecise"] ?: a[@"CycleCapacityRemain"]);
        double capacity = QINum(a[@"CycleCapacitySizePrecise"] ?: a[@"CycleCapacitySize"]);
        [future addObject:@{@"date": d, @"remain": @(remain), @"capacity": @(capacity),
                            @"reason": QIExpiryReason(QIExpiryAttributes(a))}];
    }
    [future sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        return [x[@"date"] compare:y[@"date"]];
    }];
    if (!future.count) return info;
    info.nearest = future.firstObject[@"date"];

    NSCalendar *cal = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    cal.timeZone = QIBillingTimeZone();
    NSMutableArray<QIExpiryEntry *> *sameDay = [NSMutableArray array];
    for (NSDictionary *f in future) {
        if (![cal isDate:f[@"date"] inSameDayAsDate:info.nearest]) continue;
        info.loss += QIDouble(f[@"remain"]);
        QIExpiryEntry *e = [QIExpiryEntry new];
        e.date = f[@"date"];
        e.timeText = [hmFmt stringFromDate:f[@"date"]];
        e.reason = f[@"reason"];
        e.remain = QIDouble(f[@"remain"]);
        e.capacity = QIDouble(f[@"capacity"]);
        [sameDay addObject:e];
    }
    if (sameDay.count > 2) info.extraCount = sameDay.count - 2;
    info.entries = [sameDay subarrayWithRange:NSMakeRange(0, MIN(2, sameDay.count))];

    // 构成条口径：未来 30 天内到期且仍有剩余的周期之和，与 TotalCredits 交叉校验。
    for (NSDictionary *f in future) {
        double remain = QIDouble(f[@"remain"]);
        if (remain <= 0 || [f[@"date"] compare:limit] == NSOrderedDescending) continue;
        info.rollout30 += remain;
        if (!info.rolloutStart || [f[@"date"] compare:info.rolloutStart] == NSOrderedAscending)
            info.rolloutStart = f[@"date"];
    }
    return info;
}

/// v1.6.3：Qoder CN 官网逐包 source 枚举 → 短来源名。
static NSString *QIQoderReason(id source) {
    NSString *s = [source isKindOfClass:NSString.class] ? source : @"";
    if ([s containsString:@"BONUS"]) return @"赠送包";
    if ([s containsString:@"PURCHASE"] || [s containsString:@"BUY"]) return @"购买包";
    if ([s containsString:@"SUBSCRIPTION"] || [s containsString:@"PLAN"]) return @"套餐包";
    if ([s containsString:@"ACTIVITY"] || [s containsString:@"CAMPAIGN"]) return @"活动包";
    if ([s containsString:@"COMPENS"]) return @"补偿包";
    return @"资源包";
}

/// v1.6.3：把 QIQoderWeb 同一次请求里已带回的 quota_detail 聚成 QIExpiryInfo，
/// 与 WorkBuddy 共用绘制层（三档文案 + 悬浮逐笔明细），不新增任何网络请求。
/// expires_at 为毫秒 UTC；0 / 9999 哨兵表示无固定到期；已过期与非活跃包跳过。
static QIExpiryInfo *QIQoderExpiryInfo(NSDictionary *web, double totalCredits) {
    QIExpiryInfo *info = [QIExpiryInfo new];
    info.entries = @[];
    info.totalCredits = totalCredits;
    // 末行统计的是「仍有余额、会真正损失」的包，起始日可能晚于 nearest
    // （最近一笔已用完时不会造成损失），故用「起失效」而非「起到期」，
    // 避免与浮层首行的最近到期日自相矛盾。
    info.rolloutTitle = @"起失效";
    NSArray *detail = web[@"detail"];
    if (![detail isKindOfClass:NSArray.class]) return info;

    NSDateFormatter *hmFmt = [NSDateFormatter new];
    hmFmt.dateFormat = @"HH:mm";
    hmFmt.timeZone = QIBillingTimeZone();
    NSCalendar *cal = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    cal.timeZone = QIBillingTimeZone();
    NSDate *now = [NSDate date];
    NSDate *limit = [now dateByAddingTimeInterval:30 * 86400];
    NSMutableArray<NSDictionary *> *future = [NSMutableArray array];
    NSUInteger activeCount = 0;
    for (id raw in detail) {
        if (![raw isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *x = raw;
        if (!QIBoolValue(x[@"is_active"])) continue;
        activeCount++;
        double ms = QINum(x[@"expires_at"]);
        if (ms <= 0 || ms >= 253402214400000.0) continue;   // 0 / 9999-12-31 哨兵
        NSDate *d = [NSDate dateWithTimeIntervalSince1970:ms / 1000.0];
        if ([d timeIntervalSinceNow] <= 0) continue;
        [future addObject:@{@"date": d,
                            @"remain": @(QINum(x[@"remaining_value"])),
                            @"capacity": @(QINum(x[@"limit_value"])),
                            @"reason": QIQoderReason(x[@"source"])}];
    }
    info.totalPackages = activeCount;
    [future sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"date"] compare:b[@"date"]];
    }];
    if (!future.count) return info;
    info.nearest = future.firstObject[@"date"];

    NSMutableArray<QIExpiryEntry *> *sameDay = [NSMutableArray array];
    for (NSDictionary *f in future) {
        if (![cal isDate:f[@"date"] inSameDayAsDate:info.nearest]) continue;
        info.loss += QIDouble(f[@"remain"]);
        QIExpiryEntry *e = [QIExpiryEntry new];
        e.date = f[@"date"];
        e.timeText = [hmFmt stringFromDate:f[@"date"]];
        e.reason = f[@"reason"];
        e.remain = QIDouble(f[@"remain"]);
        e.capacity = QIDouble(f[@"capacity"]);
        [sameDay addObject:e];
    }
    if (sameDay.count > 2) info.extraCount = sameDay.count - 2;
    info.entries = [sameDay subarrayWithRange:NSMakeRange(0, MIN(2, sameDay.count))];

    for (NSDictionary *f in future) {
        double remain = QIDouble(f[@"remain"]);
        if (remain <= 0 || [f[@"date"] compare:limit] == NSOrderedDescending) continue;
        info.rollout30 += remain;
        if (!info.rolloutStart || [f[@"date"] compare:info.rolloutStart] == NSOrderedAscending)
            info.rolloutStart = f[@"date"];
    }
    return info;
}

/// 把官网通道的错误压成一句短原因，供窄列 note 行显示（完整原因仍在 stderr/诊断里）。
static NSString *QIQoderWebShortReason(NSError *e) {
    NSString *m = e.localizedDescription ?: @"";
    if ([m containsString:@"会话已失效"] || [m containsString:@"HTTP 401"] || [m containsString:@"HTTP 403"])
        return @"官网会话已过期";
    if ([m containsString:@"解密失败"] || [m containsString:@"未授权"])
        return @"Chrome 授权失效";
    if ([m containsString:@"请求失败"] || [m containsString:@"HTTP"])
        return @"官网连接失败";
    if ([m containsString:@"不闭合"] || [m containsString:@"缺少逐包"] || [m containsString:@"无法解析"])
        return @"官网数据异常";
    if ([m containsString:@"Cookies"]) return @"未找到浏览器会话";
    return @"逐包效期暂不可用";
}

/// 降级时「下次到期」的展示值：只沿用静态到期日（资源包发出即固定，不随消费变化），
/// 明确带「沿用」字样；已过期或无缓存则显示「待续期」。绝不沿用任何额度金额。
- (NSString *)qoderFallbackNearLine {
    if (!_cachedQoderNearest || [_cachedQoderNearest timeIntervalSinceNow] <= 0) return @"待续期";
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"MM-dd";
    f.timeZone = QIBillingTimeZone();
    return [NSString stringWithFormat:@"%@ · 沿用", [f stringFromDate:_cachedQoderNearest]];
}

- (BOOL)applyQoder {
    QIProvider *p = _byId[@"qoder"];
    __block NSString *stderrStr = nil;
    // 任何失败文案后都追加脚本的 stderr（已截断），让瞬时故障自己说人话。
    void (^fallback)(NSString *) = ^(NSString *r) {
        NSString *reason = r;
        if (stderrStr.length) {
            NSString *tail = stderrStr.length > 240 ? [stderrStr substringToIndex:240] : stderrStr;
            reason = [NSString stringWithFormat:@"%@ · %@", r, tail];
        }
        QIMarkUnavailable(p, reason);
    };
    NSString *script = QIQoderScriptPath();
    if (![NSFileManager.defaultManager fileExistsAtPath:script]) {
        fallback(@"未找到 Qoder 取数脚本"); return NO;
    }
    // GUI 启动的 .app 默认 PATH 极简，必须用绝对路径启动 node，并注入
    // ~/.local/bin（qoderclicn）与 node 目录；执行器内部会完成 PATH 注入与环境清洗。
    NSString *node = QIResolveNodePath();
    if (!node) { fallback(@"未找到 node · 可在设置中指定路径"); return NO; }

    // v1.7.1：有界、可诊断、可自愈的子进程执行。旧版用 NSPipe 顺序阻塞读、
    // 不取退出码、空输出一律写死「node / PATH 异常」，既误报又无法自愈。
    NSDictionary *run = QIQoderRunTask(node, script, QIQoderTaskTimeout());
    QIQoderDiag(run, @"first");
    // CLI / SDK 瞬时抖动（会话切换、唤醒后首刷、进程抢占）是空输出的主要来源，
    // 同参数立刻重跑一次即可自愈，不必等 60s 短重试或 15 分钟主刷新。
    if ([run[@"reason"] length] && QIBoolValue(run[@"transient"])) {
        run = QIQoderRunTask(node, script, QIQoderTaskTimeout());
        QIQoderDiag(run, @"retry");
    }
    if ([run[@"reason"] length]) {
        // 分类原因已含退出码与 stderr，不再经 fallback 重复拼接。
        QIMarkUnavailable(p, run[@"reason"]);
        return NO;
    }
    NSData *data = run[@"out"];
    stderrStr = run[@"stderr"];   // 后续「数值不闭合」等仍可附带脚本诊断
    // v1.7.2：先整体校验类型再下标。旧版在校验 raw 之前就取 raw[@"addOnQuota"]，
    // 脚本若返回 {"raw": null} / 非字典，NSNull 不响应 objectForKeyedSubscript:，
    // 会在刷新队列上抛异常中断整轮刷新。check 的类型也一并校验。
    NSDictionary *root = QIDict([NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]);
    NSDictionary *raw = QIDict(root[@"raw"]);
    NSDictionary *check = QIDict(root[@"check"]);
    NSDictionary *addon = QIDict(raw[@"addOnQuota"]);
    if (!root || !raw || !check || !addon) { fallback(@"Qoder 返回缺少额度字段"); return NO; }
    // 三个额度字段必须真实存在且可解析；缺失或 null 不能静默当 0，
    // 否则 0+0=0 会「通过」闭合校验并显示一个假的 0 Credits。
    if (!QIHasNumber(addon[@"used"]) || !QIHasNumber(addon[@"total"]) ||
        !QIHasNumber(addon[@"remaining"])) {
        fallback(@"Qoder 额度字段缺失 · 拒绝写入"); return NO;
    }
    double used = QIDouble(addon[@"used"]), total = QIDouble(addon[@"total"]),
           rem = QIDouble(addon[@"remaining"]);
    BOOL ok = QIBoolValue(check[@"ok"]) && fabs(used + rem - total) < 1e-6 &&
              used >= 0 && rem >= 0 && total > 0;
    if (!ok) { fallback(@"数值不闭合 · 拒绝写入"); return NO; }
    double pct = QIDouble(raw[@"totalUsagePercentage"]);
    p.value = QIFormat(rem, 0);
    p.unit = @"Credits";
    p.remainPercent = MAX(0, MIN(100, 100 - pct));
    p.state = QIStateForRemain(p.remainPercent);
    p.note = @"";
    p.showNote = NO;
    p.offersRelogin = NO;
    // SDK 的 expiresAt 是账号套餐级哨兵（9999-12-31 → 无固定到期），不是资源包效期。
    // 逐包效期走官网只读接口；账号套餐口径保留在取数说明里，不与逐包效期混为一谈。
    p.detail = @"qoderclicn SDK + 官网只读接口 · 账号套餐无固定到期";
    p.expiry = nil;   // 未取到本次逐包明细，绝不展示旧浮层/旧金额

    NSString *pkgLine = [NSString stringWithFormat:@"%@ / %@", QIFormat(rem, 0), QIFormat(total, 0)];
    NSString *usedLine = [NSString stringWithFormat:@"%g%%", pct];
    NSString *nearLine = @"—", *soonLine = @"—";

    // v1.5.6：官网逐包效期（用户选 B）。v1.8.0 实测纠正：会话 Cookie 是一次性
    // 7 天 Max-Age（阿里云 SSO 登录后签发），不存在静默续期——API / 页面加载 /
    // 跨域链均不重发，「打开网页自动续 7 天」不成立。因此「下次到期」会周期性
    // 查不出来。修复：① 失败时缩短节流快速自愈；② 原因+动作可见（点击卡片一键
    // 打开登录页）；③ 静态到期日沿用并标注「沿用」（额度数值仍为本轮 SDK 实时值，
    // 绝不沿用）；④ 临期预警改为诚实文案；⑤ 自缓存 Cookie 兜底 Chrome 客户端到期。
    NSError *webErr = nil;
    NSDictionary *web = nil;
    // 自检钩子：QI_PROBE=qoderfail 时注入一次官网会话失效，验证降级文案与自愈策略。
    // 生产环境无此变量，不产生任何额外开销或请求。
    if (getenv("QI_TEST_QODER_WEB_FAIL")) {
        webErr = [NSError errorWithDomain:@"QIQoderWeb" code:1
            userInfo:@{NSLocalizedDescriptionKey:@"官网会话已失效 · 请在浏览器重新登录 Qoder CN"}];
    } else {
        web = [QIQoderWeb fetchPackageUsage:&webErr];
    }
    BOOL webOK = NO;
    if (web) {
        double wRem = QIDouble(web[@"remaining"]), wTotal = QIDouble(web[@"total"]);
        BOOL consistent = fabs(wRem - rem) < 1e-6 && fabs(wTotal - total) < 1e-6;
        if (consistent) {
            webOK = YES;
            // v1.6.3：逐包明细聚成 QIExpiryInfo，直接复用方案 G 的三档文案与悬浮浮层。
            p.expiry = QIQoderExpiryInfo(web, rem);
            _cachedQoderNearest = p.expiry.nearest;   // 静态事实，供降级时标注沿用
            _cachedQoderWebAt = [NSDate date];
            id near = web[@"nearestExpiry"];
            if ([near isKindOfClass:NSDate.class]) {
                NSDateFormatter *f = [NSDateFormatter new];
                f.dateFormat = @"MM-dd HH:mm";
                f.timeZone = QIBillingTimeZone();
                nearLine = [f stringFromDate:near];   // 兜底静态值，面板上由绘制层按三档覆盖
            } else {
                nearLine = @"无到期包";
            }
            double soon = QIDouble(web[@"soonCredits"]);
            NSInteger soonN = QIInteger(web[@"soonCount"]);
            soonLine = soonN > 0 ? [NSString stringWithFormat:@"%@ Credits", QIFormat(soon, 0)] : @"无";
            NSInteger n = QIInteger(web[@"packageCount"]);
            p.caption = [NSString stringWithFormat:@"剩余 Credits · 共 %@ · %ld 个包",
                         QIFormat(total, 0), (long)n];
            // v1.8.3：移除「Cookie 48 小时内到期」的临期预警。会话此刻有效（本轮
            // 官网接口 200、逐包已取到），Cookie 物理到期时间只是浏览器侧属性，
            // 不代表会话失效，提前喊「到期要登录」是误报、且与用户已登录的事实冲突。
            // 真正的会话失效走下方 else 分支（web 为空 / 401）才提示登录续期。
            // 会话有效时 note 保持空，与其他来源的正常态布局一致。
        } else {
            p.caption = [NSString stringWithFormat:@"剩余 Credits · 共 %@ · 效期待续期", QIFormat(total, 0)];
            p.note = @"两通道数值不一致 · 下轮自动重试";
            p.showNote = YES;
        }
    } else {
        p.caption = [NSString stringWithFormat:@"剩余 Credits · 共 %@ · 效期待续期", QIFormat(total, 0)];
        p.note = [NSString stringWithFormat:@"%@ · 点击登录续期", QIQoderWebShortReason(webErr)];
        p.showNote = YES;
        p.offersRelogin = YES;
    }
    if (!webOK) {
        nearLine = [self qoderFallbackNearLine];   // 「MM-dd · 沿用」或「待续期」
        soonLine = @"待续期";                      // 金额会随消费变化，绝不沿用
    }
    p.dims = @[
        @[@"下次到期", nearLine],
        @[@"7天内到期", soonLine],
        @[@"资源包", pkgLine],
        @[@"总体已用", usedLine],
    ];
    return webOK;
}

#pragma mark - v1.6.7 TRAE CN

static NSString *QITraeShortReason(NSError *e) {
    NSString *m = e.localizedDescription ?: @"";
    if ([m containsString:@"会话已失效"] || [m containsString:@"HTTP 401"] ||
        [m containsString:@"HTTP 403"]) return @"网页会话已过期";
    if ([m containsString:@"未授权"] || [m containsString:@"解密"]) return @"Chrome 授权失效";
    if ([m containsString:@"浏览器会话"]) return @"未找到浏览器会话";
    if ([m containsString:@"请求失败"] || [m containsString:@"HTTP"]) return @"接口连接失败";
    if ([m containsString:@"不闭合"] || [m containsString:@"缺少"] ||
        [m containsString:@"无法解析"]) return @"接口数据异常";
    return @"积分暂不可用";
}

/// v1.6.8：把 QITraeWeb 已带回的逐包明细聚成 QIExpiryInfo，与 WorkBuddy / Qoder
/// 共用绘制层的三档文案与悬浮逐包浮层，零新增请求。口径与 QIQoderExpiryInfo
/// 一致：nearest 取未来最近一笔，loss 为同日剩余之和，rollout30 为 30 天内
/// 仍有剩余的到期包合计，entries 最多 2 笔同日明细。
static QIExpiryInfo *QITraeExpiryInfo(NSDictionary *r, double totalCredits) {
    QIExpiryInfo *info = [QIExpiryInfo new];
    info.entries = @[];
    info.totalCredits = totalCredits;
    info.rolloutTitle = @"起失效";
    info.totalPackages = (NSUInteger)MAX(0, QIInteger(r[@"packCount"]));
    NSArray *detail = r[@"detail"];
    if (![detail isKindOfClass:NSArray.class]) return info;

    NSDateFormatter *hm = [NSDateFormatter new];
    hm.dateFormat = @"HH:mm";
    hm.timeZone = QIBillingTimeZone();
    NSCalendar *cal = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    cal.timeZone = QIBillingTimeZone();
    NSDate *limit = [[NSDate date] dateByAddingTimeInterval:30 * 86400];

    NSMutableArray<NSDictionary *> *future = [NSMutableArray array];
    for (id raw in detail) {
        if (![raw isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *x = raw;
        NSDate *d = [x[@"expire_at"] isKindOfClass:NSDate.class] ? x[@"expire_at"] : nil;
        if (!d || [d timeIntervalSinceNow] <= 0) continue;
        NSString *reason = [x[@"name"] isKindOfClass:NSString.class] ? x[@"name"] : @"积分包";
        [future addObject:@{ @"date": d, @"remain": @(QINum(x[@"remain"])),
                             @"capacity": @(QINum(x[@"limit"])), @"reason": reason }];
    }
    [future sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"date"] compare:b[@"date"]];
    }];
    if (!future.count) return info;
    info.nearest = future.firstObject[@"date"];

    for (NSDictionary *f in future) {
        double remain = QIDouble(f[@"remain"]);
        if (remain <= 0 || [f[@"date"] compare:limit] == NSOrderedDescending) continue;
        info.rollout30 += remain;
        if (!info.rolloutStart || [f[@"date"] compare:info.rolloutStart] == NSOrderedAscending)
            info.rolloutStart = f[@"date"];
    }
    NSMutableArray<QIExpiryEntry *> *sameDay = [NSMutableArray array];
    for (NSDictionary *f in future) {
        if (![cal isDate:f[@"date"] inSameDayAsDate:info.nearest]) continue;
        info.loss += QIDouble(f[@"remain"]);
        QIExpiryEntry *e = [QIExpiryEntry new];
        e.date = f[@"date"];
        e.timeText = [hm stringFromDate:f[@"date"]];
        e.reason = f[@"reason"];
        e.remain = QIDouble(f[@"remain"]);
        e.capacity = QIDouble(f[@"capacity"]);
        [sameDay addObject:e];
    }
    if (sameDay.count > 2) info.extraCount = sameDay.count - 2;
    info.entries = [sameDay subarrayWithRange:NSMakeRange(0, MIN(2, sameDay.count))];
    return info;
}

- (BOOL)applyTrae {
    QIProvider *p = _byId[@"trae"];
    NSError *err = nil;
    NSDictionary *r = nil;
    // 自检钩子：注入一次会话失效，验证降级文案；生产环境无此变量，零开销。
    if (getenv("QI_TEST_TRAE_FAIL")) {
        err = [NSError errorWithDomain:@"QITraeWeb" code:1
            userInfo:@{NSLocalizedDescriptionKey:@"网页会话已失效 · 请在浏览器重新登录 www.trae.cn"}];
    } else {
        r = [QITraeWeb fetchCredits:&err];
    }
    if (!r) {
        // v1.7.7：点这张卡片即可唤起 Chrome 重新登录，不再让用户自己找网址。
        QIMarkUnavailable(p, [NSString stringWithFormat:@"%@ · 点此重新登录",
                              QITraeShortReason(err)]);
        p.detail = @"Chrome 会话 Cookie → api.trae.cn 只读接口";
        return NO;
    }

    double total = QIDouble(r[@"total"]), rem = QIDouble(r[@"remaining"]);
    NSInteger packs = QIInteger(r[@"packCount"]);
    p.value = QIFormat(rem, 2);
    p.unit = @"积分";
    p.remainPercent = MAX(0, MIN(100, total > 0 ? rem / total * 100.0 : 0));
    p.state = QIStateForRemain(p.remainPercent);
    p.detail = @"IDE token 优先 → Chrome 中国站 Cookie 兜底 → api.trae.cn 只读接口";
    // 悬浮可展开逐包明细，与 WorkBuddy / Qoder 完全一致。
    QIExpiryInfo *exp = QITraeExpiryInfo(r, total);
    p.expiry = exp;
    // v1.8.12：total 是「当前有效包的累计发放额」（签到包每天新增），
    // 不是可用额度。remainPercent 只做进度参考；若 30 天内将损失超过一半
    // 当前余额，至少给橙色，避免累计分母把临期风险冲淡。
    if (rem > 0 && exp.rollout30 > 0 && exp.rollout30 / rem >= 0.5 &&
        p.state < QIStateWarning) p.state = QIStateWarning;
    p.note = @""; p.showNote = NO;

    // v1.7.9：账号结构校验（复盘 §6-3）。浏览器若登的是另一个账号，只有 500
    // 的「每月登录赠送」，不是接口故障。明确提示，避免静默显示错账号数据。
    // 放在 note 重置之后，否则会被上面的清空覆盖。
    NSString *credSrc = [r[@"credentialSource"] isKindOfClass:NSString.class]
                      ? r[@"credentialSource"] : @"unknown";
    BOOL wrongAccount = QIBoolValue(r[@"wrongAccountSuspect"]);
    if (wrongAccount) {
        p.note = [NSString stringWithFormat:@"%@ 会话 · 疑似非 IDE 账号，请用 IDE 账号登录",
                  [credSrc isEqualToString:@"ide"] ? @"IDE" : @"浏览器"];
        p.showNote = YES;
    }

    // v1.8.12：total 是有效包的累计发放额（含已用），不是当前可用。
    // 原「共 4,500 · 22 个包」会被读成「还有 4500 积分」，明确写成累计发放。
    p.caption = [NSString stringWithFormat:@"剩余积分 · %ld 包 · 累计发放 %@",
                 (long)packs, QIFormat(total, 0)];

    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"MM-dd HH:mm"; f.timeZone = QIBillingTimeZone();
    id near = r[@"nearestExpiry"];
    NSString *nearLine = [near isKindOfClass:NSDate.class] ? [f stringFromDate:near] : @"无到期包";
    // 与浮层末行同源，避免两处数字口径不一致。
    double soon = exp.rollout30;
    NSString *soonLine = soon > 0
        ? [NSString stringWithFormat:@"%@ 积分", QIFormat(soon, 2)] : @"无";
    NSString *membership = [r[@"membership"] isKindOfClass:NSString.class] ? r[@"membership"] : @"";

    // v1.6.8：四个维度对齐其他来源 —— ① 到期行（label 由绘制层按三档覆盖为
    // 今日 / 明日 / 下次到期） ② 剩余 / 总量 ③ 会员档位（真实权益名）
    // ④ 30 天内到期。不再重复堆「总积分 / 已用积分」这类与主数值冗余的行。
    p.dims = @[
        @[@"下次到期", nearLine],
        @[@"剩余 / 累计发放", [NSString stringWithFormat:@"%@ / %@",
                          QIFormat(rem, 2), QIFormat(total, 0)]],
        @[@"会员档位", membership.length ? membership : @"—"],
        @[@"30天内到期", soonLine],
    ];

    // 会话 Cookie 有效期约 60 天，比 Qoder 的 7 天滑动窗口稳得多。
    // 仅在 72 小时内到期时提前提示，避免临期突然查不到。
    id cexp = r[@"cookieExpires"];
    if (!wrongAccount && [cexp isKindOfClass:NSDate.class]) {
        NSTimeInterval left = [cexp timeIntervalSinceNow];
        if (left > 0 && left < 72 * 3600) {
            NSDateFormatter *g = [NSDateFormatter new];
            g.dateFormat = @"MM-dd HH:mm"; g.timeZone = QIBillingTimeZone();
            p.note = [NSString stringWithFormat:@"网页会话 %@ 到期 · 点此重新登录",
                      [g stringFromDate:cexp]];
            p.showNote = YES;
        }
    }
    return YES;
}

#pragma mark - v1.7.0 QuWork

static NSString *QIQuWorkShortReason(NSError *e) {
    NSString *m = e.localizedDescription ?: @"";
    if ([m containsString:@"未找到"] || [m containsString:@"数据库"])
        return @"本机未登录 QuWork";
    if ([m containsString:@"地域"]) return @"网络地域受限";
    if ([m containsString:@"登录"] || [m containsString:@"会话"])
        return @"登录态已失效";
    if ([m containsString:@"连接失败"] || [m containsString:@"HTTP"])
        return @"接口连接失败";
    if ([m containsString:@"权限不足"]) return @"接口权限不足";
    if ([m containsString:@"不闭合"] || [m containsString:@"字段"] ||
        [m containsString:@"格式"] || [m containsString:@"数值"] ||
        [m containsString:@"响应"] || [m containsString:@"异常"])
        return @"接口数据异常";
    return @"积分暂不可用";
}

/// QuWork 只有「余额」，没有总量上限 / 积分包 / 消费明细 / 具体到期日期。
/// 四行维度全部取自文档确认过的真实字段，缺失项用兜底文案，绝不编造。
- (BOOL)applyQuWork {
    QIProvider *p = _byId[@"quwork"];
    NSError *err = nil;
    NSDictionary *r = [QIQuWorkWeb fetchCredits:&err];
    if (!r) {
        QIMarkUnavailable(p, [NSString stringWithFormat:@"%@ · 打开 QuWork 客户端登录",
                              QIQuWorkShortReason(err)]);
        p.detail = @"本机 auth_session → llm.rrzu.com 只读接口";
        return NO;
    }

    double total = QIDouble(r[@"total"]);
    double permanent = QIDouble(r[@"permanent"]);
    double limited = QIDouble(r[@"limited"]);
    p.value = QIFormat(total, 2);
    p.unit = @"积分";
    // 没有「总量 / 已用」概念，余额就是全部可用额度；进度条满格表示全额可用，
    // 不编造 consumed / capacity，也不套用别的来源的剩余百分比。
    p.remainPercent = 100.0;
    p.state = QIStateForRemain(p.remainPercent);
    p.detail = @"本机 auth_session → llm.rrzu.com 只读接口";
    p.expiry = nil;              // 没有具体到期日期，首行走普通文本行
    p.note = @""; p.showNote = NO;

    NSString *plan = [r[@"planName"] isKindOfClass:NSString.class] ? r[@"planName"] : @"";
    p.caption = [NSString stringWithFormat:@"永久 %@ · 限时 %@",
                 QIFormat(permanent, 2), QIFormat(limited, 2)];

    // ① 到期维度：limited=0 时按文档口径显示「无到期积分」，不是「0 积分到期」；
    //    limited>0 时也只说「日期不可知」，QuWork 不提供限时积分的具体到期日。
    NSString *expiryLine = limited > 0
        ? [NSString stringWithFormat:@"限时 %@ · 日期不可知", QIFormat(limited, 2)]
        : @"无到期积分";
    // ③ 套餐：active_subscription=null 时兜底，不显示「—」让人以为取数失败。
    NSString *planLine = plan.length ? plan : @"暂无月付套餐";
    // ④ 签到：接口失败时降级为「未知」，不假装 0 天 / 未签到。
    NSString *signLine;
    if (QIBoolValue(r[@"dailyAvailable"])) {
        signLine = [NSString stringWithFormat:@"%ld 天 · %@",
                    (long)QIInteger(r[@"consecutiveDays"]),
                    QIBoolValue(r[@"claimed"]) ? @"今日已签" : @"今日未签"];
    } else {
        signLine = @"状态未知";
    }

    p.dims = @[
        @[@"下次到期", expiryLine],
        @[@"永久积分", QIFormat(permanent, 2)],
        @[@"会员档位", planLine],
        @[@"连续签到", signLine],
    ];

    // 令牌 30 天有效，临近到期只做只读提示：不调用 /api/user/refresh
    //（会签发新令牌并需改写客户端数据库，超出只读边界）。
    id texp = r[@"tokenExpires"];
    if ([texp isKindOfClass:NSDate.class]) {
        NSTimeInterval left = [(NSDate *)texp timeIntervalSinceNow];
        if (left > 0 && left < 7 * 86400) {
            NSDateFormatter *g = [NSDateFormatter new];
            g.dateFormat = @"MM-dd HH:mm"; g.timeZone = QIBillingTimeZone();
            p.note = [NSString stringWithFormat:@"登录令牌 %@ 到期 · 打开 QuWork 客户端续期",
                      [g stringFromDate:texp]];
            p.showNote = YES;
        }
    }
    return YES;
}

#pragma mark - v1.8.1 MiniMax

static NSString *QIMiniMaxShortReason(NSError *e) {
    NSString *m = e.localizedDescription ?: @"";
    if ([m containsString:@"未找到"] || [m containsString:@"未登录"]) return @"MiniMax 未登录";
    if ([m containsString:@"过期"] || [m containsString:@"续期"]) return @"令牌待续期";
    if ([m containsString:@"业务错误"] || [m containsString:@"签名"]) return @"接口鉴权失败";
    if ([m containsString:@"不闭合"] || [m containsString:@"字段"] || [m containsString:@"缺失"])
        return @"接口数据异常";
    if ([m containsString:@"超时"] || [m containsString:@"失败"] || [m containsString:@"HTTP"])
        return @"接口连接失败";
    return @"积分暂不可用";
}

/// MiniMax 积分：余额只看 op_credit_summary.total_remaining_amount（已迁移账号的
/// total_remains_credit / opcredit_balance 恒为 0，绝不能用）。明细只用于到期维度。
- (BOOL)applyMiniMax {
    QIProvider *p = _byId[@"minimax"];
    NSError *err = nil;
    NSDictionary *r = [QIMiniMaxWeb fetchCredits:&err];
    if (!r) {
        QIMarkUnavailable(p, [NSString stringWithFormat:@"%@ · 打开 MiniMax Code 登录",
                              QIMiniMaxShortReason(err)]);
        p.detail = @"本机 auth.json → agent.minimax.cn · OAuth 自动续期";
        return NO;
    }
    double total = QIDouble(r[@"total"]);
    double purchased = QIDouble(r[@"purchased"]);
    double free = QIDouble(r[@"free"]);
    p.value = QIFormat(total, 2);
    p.unit = @"积分";
    p.caption = [NSString stringWithFormat:@"剩余积分 · 付费 %@ + 免费 %@",
                 QIFormat(purchased, 0), QIFormat(free, 0)];
    p.plan = QIDouble(r[@"planType"]) > 0 ? @"付费 / 免费积分" : @"免费积分";
    p.detail = @"本机 auth.json → agent.minimax.cn · OAuth 自动续期（签名头）";
    // 用余额相对「付费+免费总额」当进度参考没有意义（余额就是当前可用），
    // 这里按免费积分中签到来源的持续性给满格，不编造已用/总量比例。
    p.remainPercent = 100.0;
    p.state = QIStateForRemain(p.remainPercent);

    // 到期浮层：用逐笔明细的最近到期 + 30 天内临期，构造 QIExpiryInfo。
    // v1.8.2：补全 entries / loss / rolloutStart / totalPackages —— 之前只填了
    // nearest / rollout30，rolloutStart=nil 让浮层末行误显示「近期无失效」，
    // entries 空让逐笔明细看不到，与卡片 note 的「即将失效」自相矛盾。
    QIExpiryInfo *exp = [QIExpiryInfo new];
    exp.entries = @[];
    exp.totalCredits = total;
    id nearRaw = r[@"nearestExpiry"];
    if ([nearRaw isKindOfClass:NSDate.class]) exp.nearest = nearRaw;
    exp.rollout30 = QIDouble(r[@"soonCredits"]);
    exp.rolloutTitle = @"起失效";
    NSArray *detailRows = QIArray(r[@"details"]) ?: @[];
    NSCalendar *cal = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    cal.timeZone = QIBillingTimeZone();
    NSDateFormatter *hmFmt = [NSDateFormatter new];
    hmFmt.dateFormat = @"HH:mm"; hmFmt.timeZone = QIBillingTimeZone();
    NSDate *limit = [[NSDate date] dateByAddingTimeInterval:30 * 86400];
    // 未过期且仍有余额的活跃笔（30 天内最早到期 = rolloutStart，即真正「起失效」日）。
    NSMutableArray<QIExpiryEntry *> *sameDay = [NSMutableArray array];
    NSUInteger activePackages = 0;
    for (NSDictionary *d in detailRows) {
        if (![d isKindOfClass:NSDictionary.class]) continue;
        NSDate *date = [d[@"date"] isKindOfClass:NSDate.class] ? d[@"date"] : nil;
        if (!date || QIBoolValue(d[@"expired"])) continue;
        double remain = QIDouble(d[@"remain"]);
        if (remain <= 0) continue;                 // 已用尽不造成损失，不计活跃
        activePackages++;
        if ([date compare:limit] != NSOrderedDescending &&
            (!exp.rolloutStart || [date compare:exp.rolloutStart] == NSOrderedAscending))
            exp.rolloutStart = date;
        if (!exp.nearest || ![cal isDate:date inSameDayAsDate:exp.nearest]) continue;
        QIExpiryEntry *e = [QIExpiryEntry new];
        e.date = date;
        e.timeText = [hmFmt stringFromDate:date];
        e.reason = QIInteger(d[@"type"]) == 1 ? @"购买" : @"签到";
        e.remain = remain;
        e.capacity = QIDouble(d[@"capacity"]);
        exp.loss += remain;
        [sameDay addObject:e];
    }
    exp.totalPackages = activePackages;
    if (sameDay.count > 2) exp.extraCount = sameDay.count - 2;
    exp.entries = [sameDay subarrayWithRange:NSMakeRange(0, MIN(2, sameDay.count))];
    p.expiry = exp;

    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"MM-dd HH:mm"; f.timeZone = QIBillingTimeZone();
    NSString *nearLine = exp.nearest ? [f stringFromDate:exp.nearest] : @"无到期积分";
    NSString *signLine = QIBoolValue(r[@"todaySigned"]) ? @"今日已签"
        : (QIDouble(r[@"nextReward"]) > 0
           ? [NSString stringWithFormat:@"下次 +%@", QIFormat(QIDouble(r[@"nextReward"]), 0)] : @"未签");
    p.dims = @[
        @[@"下次到期", nearLine],
        @[@"付费积分", QIFormat(purchased, 2)],
        @[@"免费积分", QIFormat(free, 2)],
        @[@"今日签到", signLine],
    ];
    // v1.8.3：移除底部常驻 note「X 积分 · N 笔 · 即将失效」——其他来源正常态
    // 都没有这行，纯属额外加的内容，破坏布局一致性。逐笔到期信息仍保留在
    // 悬浮浮层（hover 才出现，不占默认界面），下次到期维度行也照常显示。
    p.note = @"";
    p.showNote = NO;
    p.offersRelogin = NO;
    return YES;
}

/// v1.8.4：MonkeyCode 积分（余额制，毫积分 ÷1000）。
/// 布局严格与现有来源一致：只有 4 行维度，不加底部常驻 note（v1.8.3 教训）。
/// 无逐笔到期概念（流水不闭合），p.expiry 保持 nil，不显示悬浮浮层。
- (BOOL)applyMonkeyCode {
    QIProvider *p = _byId[@"monkeycode"];
    NSError *err = nil;
    NSDictionary *r = [QIMonkeyCodeWeb fetchCredits:&err];
    if (!r) {
        QIMarkUnavailable(p, [NSString stringWithFormat:@"%@ · 打开 MonkeyCode 登录",
                              err.localizedDescription ?: @"会话不可用"]);
        p.detail = @"本机明文 Cookie → monkeycode-ai.com 只读接口";
        return NO;
    }
    double remaining = QIDouble(r[@"remaining"]);
    NSInteger display = QIInteger(r[@"display"]);
    p.value = [NSString stringWithFormat:@"%ld", (long)display];  // 与官方钱包 UI（ceil）一致
    p.unit = @"积分";
    p.caption = [NSString stringWithFormat:@"剩余积分 · 精确 %@", QIFormat(remaining, 3)];
    p.plan = QIStr(r[@"plan"]).length
        ? [NSString stringWithFormat:@"%@ · 积分余额", [r[@"plan"] uppercaseString]]
        : @"积分余额 · 毫积分换算";
    p.detail = @"本机明文 Cookie → monkeycode-ai.com 只读接口（余额 ÷1000）";
    // 余额是当前可用量，进度条按满格；不用历史累计/流水当分母（文档明确流水不闭合）。
    p.remainPercent = 100.0;
    p.state = QIStateForRemain(p.remainPercent);
    p.expiry = nil;

    NSString *signLine = QIBoolValue(r[@"checkedIn"]) ? @"今日已签" : @"未签";
    double dtBal = QIDouble(r[@"dailyTokenBalance"]), dtLimit = QIDouble(r[@"dailyTokenLimit"]);
    NSString *tokenLine = dtLimit > 0
        ? [NSString stringWithFormat:@"%@ / %@", QIFormat(dtBal, 0), QIFormat(dtLimit, 0)]
        : @"不适用";
    NSString *planLine = QIStr(r[@"plan"]).length
        ? [QIStr(r[@"plan"]) uppercaseString] : @"—";
    NSString *userLine = QIStr(r[@"userName"]).length ? QIStr(r[@"userName"])
        : (QIStr(r[@"userId"]).length ? QIStr(r[@"userId"]) : @"—");
    p.dims = @[
        @[@"今日签到", signLine],
        @[@"每日 Token", tokenLine],
        @[@"会员档位", planLine],
        @[@"账号", userLine],
    ];
    p.note = @"";          // 正常态无额外提示行，与其他来源布局一致
    p.showNote = NO;
    p.offersRelogin = NO;  // MonkeyCode 无 App 内登录续期窗口，提示文案已指引用客户端登录
    return YES;
}

/// v1.8.7：官网逐包最近到期日的短文案（兜底沿用标注用）。
static NSString *QIDateTextForQoderIntl(NSDate *d) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"MM-dd HH:mm";
    f.timeZone = QIBillingTimeZone();
    return [f stringFromDate:d] ?: @"—";
}

/// v1.8.7：Qoder 国际版积分——改为「官网 big_model_credits 为主 + SDK 兜底」双通道。
/// 用户截图（qoder.com/account/usage「用量明细」）显示的就是官网口径：
///   套餐内 16/300 剩 284、个人资源包 3×100 剩 300、总可用 584。
/// 与 SDK getUsageInfo()（套餐 288 + addOn 200 = 488）是不同口径、数值对不上；
/// 官网才是有真实逐包到期明细的那一路，故主数值与逐包浮层都以官网为准。
/// 官网会话（7 天不续期）失效时回退 SDK 兜底，标注效期待续期，绝不沿用旧金额。
/// 布局严格与现有来源一致：4 行维度，不加底部常驻 note（v1.8.3 教训）。
- (BOOL)applyQoderIntl {
    QIProvider *p = _byId[@"qoder-intl"];
    NSError *webErr = nil;
    NSDictionary *web = [QIQoderIntlWeb fetchUsage:&webErr];
    if (web) {
        // v1.8.8：主数值取 total_quota.remaining_value（真实剩余），不是 limit_value（总额度）。
        // 此前误取 limit，消耗 16 后仍显示 600（满额）；真实剩余 = 套餐 284 + 资源包 300 = 584。
        double total = QIDouble(web[@"remaining"]);
        double planRemain = QIDouble(web[@"planRemaining"]);
        double totalLimit = QIDouble(web[@"totalLimit"]);
        double rpRemain = QIDouble(web[@"resourceRemaining"]);   // 官网权威值（含专用包），不反推
        NSInteger packs = QIInteger(web[@"packageCount"]);
        p.value = QIFormat(total, 0);
        p.unit = @"Credits";
        p.caption = [NSString stringWithFormat:@"剩余 Credits · %ld 个资源包", (long)packs];
        p.plan = @"套餐内 + 资源包";
        p.detail = @"qoder.com 官网 big_model_credits · 逐包只读";
        // v1.8.10：状态色分母必须与主数值同口径（全局 total），不是只按套餐。
        // 此前 planRemain/planTotal 会让「套餐用尽但资源包充足」误报红；
        // 对齐 CN 的 totalUsagePercentage（覆盖所有桶）口径。
        p.remainPercent = totalLimit > 0 ? MAX(0, MIN(100, total / totalLimit * 100.0)) : 100.0;
        p.state = QIStateForRemain(p.remainPercent);
        p.expiry = QIQoderExpiryInfo(web, total);        // 复用 CN 通用逐包聚合
        _cachedQoderIntlNearest = p.expiry.nearest;      // 静态事实，兜底时标注沿用
        id pr = web[@"planResetAt"];
        _cachedQoderIntlReset = [pr isKindOfClass:NSDate.class] ? pr : nil;  // v1.8.10：兜底沿用
        _cachedQoderIntlWebAt = [NSDate date];

        id near = web[@"nearestExpiry"];
        NSString *nearLine = @"无到期包";
        if ([near isKindOfClass:NSDate.class]) {
            NSDateFormatter *f = [NSDateFormatter new];
            f.dateFormat = @"MM-dd HH:mm";
            f.timeZone = QIBillingTimeZone();
            nearLine = [f stringFromDate:near];           // 绘制层会按三档覆盖成「下次到期 · N天后」
        }
        // v1.8.8：套餐月度配额刷新日（nextResetAt）与资源包失效日是两类事件，
        // 用户要求两者都展示。绘制层固定 4 行，故把国际版恒为「无」的「7天内到期」
        // 一行改作「套餐刷新」；第 1 行仍是资源包失效（带逐包浮层），两日期同屏。
        id reset = web[@"planResetAt"];
        NSString *resetLine = @"—";
        if ([reset isKindOfClass:NSDate.class]) {
            NSDateFormatter *rf = [NSDateFormatter new];
            rf.dateFormat = @"MM-dd HH:mm";
            rf.timeZone = QIBillingTimeZone();
            resetLine = [rf stringFromDate:reset];
        }
        p.dims = @[
            @[@"下次到期", nearLine],
            @[@"套餐刷新", resetLine],
            @[@"套餐内剩余", QIFormat(planRemain, 0)],
            @[@"资源包剩余", QIFormat(rpRemain, 0)],
        ];
        p.note = @"";
        p.showNote = NO;
        p.offersRelogin = NO;
        return YES;
    }

    // 官网通道不可用（多为会话失效）→ 回退 SDK 子进程，主数值用 SDK 汇总，
    // 逐包效期沿用上次静态日期并标注，金额绝不沿用。
    NSString *script = QIQoderIntlScriptPath();
    if (![NSFileManager.defaultManager fileExistsAtPath:script]) {
        QIMarkUnavailable(p, [NSString stringWithFormat:@"%@ · 可在 qoder.com 重新登录",
                              webErr.localizedDescription ?: @"官网会话不可用"]);
        return NO;
    }
    NSString *node = QIResolveNodePath();
    if (!node) { QIMarkUnavailable(p, @"未找到 node · 可在设置中指定路径"); return NO; }
    NSDictionary *run = QIQoderRunTask(node, script, QIQoderTaskTimeout());
    // v1.9.2：纯解析钩子。指向 JSON 文件时用文件内容替换 SDK 输出，
    // 不跑子进程，供 qoderintlfail 探针覆盖归零 / 负值边界。
    NSString *sdkFixture = NSProcessInfo.processInfo.environment[@"QI_QODERINTL_SDK_FIXTURE"];
    if (sdkFixture.length) {
        NSData *fd = [NSData dataWithContentsOfFile:sdkFixture];
        // run 是子进程结果包装：SDK 输出在 run[@"out"]，不是 run 本身。
        if (fd.length) run = @{ @"out": fd };
    }
    QIQoderDiag(run, @"intl1");
    if ([run[@"reason"] length] && QIBoolValue(run[@"transient"])) {
        run = QIQoderRunTask(node, script, QIQoderTaskTimeout());
        QIQoderDiag(run, @"intl2");
    }
    if ([run[@"reason"] length]) { QIMarkUnavailable(p, run[@"reason"]); return NO; }
    NSDictionary *root = QIDict([NSJSONSerialization JSONObjectWithData:run[@"out"] options:0 error:NULL]);
    if (!root || !QIBoolValue(root[@"ok"])) {
        QIMarkUnavailable(p, @"Qoder 国际版两通道均不可用 · 请重新登录");
        return NO;
    }
    NSDictionary *plan = QIDict(root[@"plan"]), *addOn = QIDict(root[@"addOn"]);
    NSDictionary *org = QIDict(root[@"org"]);   // v1.8.10：对应官网 dedicated 桶（总量 cap）
    BOOL planOK = [QIStr(plan[@"status"]) isEqualToString:@"ok"];
    BOOL addOnOK = [QIStr(addOn[@"status"]) isEqualToString:@"ok"];
    // org 有 available=false 时不计入（与 helper 的 summable 过滤一致）。
    BOOL orgOK = [QIStr(org[@"status"]) isEqualToString:@"ok"] && QIBoolValue(org[@"available"]);
    if (!planOK && !addOnOK && !orgOK) { QIMarkUnavailable(p, @"Qoder 国际版无可用额度桶"); return NO; }
    double pRem = planOK ? QIDouble(plan[@"remaining"]) : 0;
    double pTot = planOK ? QIDouble(plan[@"total"]) : 0;
    double aRem = addOnOK ? QIDouble(addOn[@"remaining"]) : 0;
    double aTot = addOnOK ? QIDouble(addOn[@"total"]) : 0;
    double oRem = orgOK ? QIDouble(org[@"remaining"]) : 0;
    double oTot = orgOK ? QIDouble(org[@"total"]) : 0;
    double available = QIDouble(root[@"availableRemaining"]);
    double sumRem = pRem + aRem + oRem, sumTot = pTot + aTot + oTot;
    // v1.8.10：主数值必须与各桶剩余闭合。
    // v1.9.2：余额归零是合法状态（额度用完），旧版 `available > 0` 把 0 判成
    // 「字段缺失」误报不可用。改为非负即可，负数 / 不闭合仍拒绝。
    if (!isfinite(available) || available < 0 || fabs(available - sumRem) > 1e-6) {
        QIMarkUnavailable(p, @"Qoder 国际版额度数值异常 · 拒绝写入"); return NO;
    }
    p.value = QIFormat(available, 0);
    p.unit = @"Credits";
    p.caption = [NSString stringWithFormat:@"剩余 Credits · 共 %@ · 效期待续期", QIFormat(sumTot, 0)];
    p.plan = @"套餐内 + 资源包";
    p.detail = @"官网会话失效 · SDK getUsageInfo() 兜底";
    // v1.8.10：状态色全局口径，与主数值一致；无分母时保持占位而非默认绿。
    p.remainPercent = sumTot > 0 ? MAX(0, MIN(100, available / sumTot * 100.0)) : 0;
    p.state = sumTot > 0 ? QIStateForRemain(p.remainPercent) : QIStatePending;
    // 兜底无本次实测的逐包明细，不展示浮层；卡片第一行用缓存标注「沿用」。
    // v1.8.9 全局「最近临期」只遍历 expiry.rolloutStart，故沿用的陈旧日期不会
    // 混入页脚——这是刻意的：降级态的旧日期不该冒充当前有效临期。
    p.expiry = nil;
    NSString *nearLine = _cachedQoderIntlNearest
        ? [NSString stringWithFormat:@"%@ · 沿用",
           QIDateTextForQoderIntl(_cachedQoderIntlNearest)] : @"待续期";
    NSString *resetLine = _cachedQoderIntlReset
        ? [NSString stringWithFormat:@"%@ · 沿用",
           QIDateTextForQoderIntl(_cachedQoderIntlReset)] : @"待续期";
    p.dims = @[
        @[@"下次到期", nearLine],
        @[@"套餐刷新", resetLine],   // v1.8.10：与官网成功分支同标签，不再跳变
        @[@"套餐内剩余", QIFormat(pRem, 0)],
        @[@"资源包剩余", QIFormat(aRem + oRem, 0)],   // 含组织/专用包
    ];
    // v1.8.16：只有会话失效/缺失才提示登录；数据校验失败是取数问题，
    // 让用户重新登录也解决不了，别再误导（用户已登录仍显示「点击登录续期」）。
    NSString *reason = webErr.localizedDescription ?: @"官网取数失败";
    BOOL sessionIssue = ([reason containsString:@"会话"] || [reason containsString:@"登录"] ||
                         [reason containsString:@"未找到"] || [reason containsString:@"HTTP 401"] ||
                         [reason containsString:@"HTTP 403"]);
    p.note = sessionIssue
        ? [NSString stringWithFormat:@"%@ · 点击登录续期", reason]
        : [NSString stringWithFormat:@"%@ · 待官网修复", reason];
    p.showNote = YES;
    p.offersRelogin = YES;
    return YES;
}

/// v1.9.0：TeleAgent 积分。Cookie 直连只读，逐包明细复用 Qoder 的浮层绘制。
- (BOOL)applyTeleAgent {
    QIProvider *p = _byId[@"teleagent"];
    NSError *err = nil;
    NSDictionary *r = [QITeleAgentWeb fetchCredits:&err];
    if (!r) {
        NSString *reason = err.localizedDescription ?: @"本机取数失败";
        BOOL sessionIssue = ([reason containsString:@"会话"] || [reason containsString:@"Cookie"] ||
                             [reason containsString:@"登录"]);
        QIMarkUnavailable(p, sessionIssue
            ? [NSString stringWithFormat:@"%@ · 更新控制台 Cookie", reason]
            : [NSString stringWithFormat:@"%@ · 待官网修复", reason]);
        p.detail = @"本机 Cookie → agent.teleai.com.cn · 逐包只读";
        return NO;
    }
    double remaining = QIDouble(r[@"remaining"]);
    double granted = QIDouble(r[@"totalGranted"]);
    double remainPct = QIDouble(r[@"remainPercent"]);
    p.value = QIFormat(remaining, 2);
    p.unit = @"积分";
    p.plan = [r[@"planName"] isKindOfClass:NSString.class] ? r[@"planName"] : @"免费版";
    p.caption = [NSString stringWithFormat:@"积分余额 · 累计发放 %@", QIFormat(granted, 0)];
    p.detail = @"本机 Cookie → agent.teleai.com.cn · 逐包只读";
    p.remainPercent = MAX(0, MIN(100, remainPct));   // 官网 usage_percent 已是「剩余%」
    p.state = QIStateForRemain(p.remainPercent);
    p.expiry = QIQoderExpiryInfo(r, remaining);      // 复用逐包聚合与悬浮浮层
    p.note = @""; p.showNote = NO; p.offersRelogin = NO;
    NSString *near = p.expiry.nearest
        ? [NSString stringWithFormat:@"%@ 起失效",
           QIDateTextForQoderIntl(p.expiry.nearest)] : @"无到期";
    p.dims = @[
        @[@"下次到期", near],
        @[@"30天将失效", QIFormat(QIDouble(r[@"rollout30"]), 2)],
        @[@"已用比例", [NSString stringWithFormat:@"%.1f%%", QIDouble(r[@"usedPercent"])]],
        @[@"有效积分包", [NSString stringWithFormat:@"%lu", (unsigned long)QIInteger(r[@"packageCount"])]],
    ];
    return YES;
}

- (void)applyCursorForce:(BOOL)force allowKeychain:(BOOL)allowKeychain {
    QIProvider *p = _byId[@"cursor"];
    void (^fallback)(NSString *) = ^(NSString *reason) { QIMarkUnavailable(p, reason); };
    // 自动通道优先：本地会话 +（仅显式授权时）钥匙串解 v10 密文；
    // 失败才回落到用户粘贴的手动令牌。任何路径失败都不显示旧值。
    NSString *stored = QICursorStoredToken(@"cursorAuth/accessToken");
    NSString *token = stored ? QIRevealCursorToken(stored, allowKeychain) : nil;
    BOOL usedManual = NO;
    if (!token.length) {
        token = [QIKeychain manualTokenForSlot:@"QI_CURSOR_TOKEN"];
        usedManual = token.length > 0;
    }
    if (!token.length) {
        fallback(force ? @"未获得钥匙串授权 · 可在设置中改用手动令牌" : @"等待授权 / 手动令牌");
        if (force) self.cursorAuthorized = NO;
        return;
    }
    if (force) {
        self.cursorAuthorized = YES;
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"QI.cursorAuthorized.v1"];
    }
    p.plan = usedManual ? @"手动令牌 · 用量百分比制" : @"用量百分比制";
    NSError *err = nil;
    NSDictionary *period = QICursorPeriod(token, &err);
    // v1.7.5：瞬时网络故障（DNS 抖动 / 连接被重置 / TLS 握手失败，表现为
    // HTTP 0）立刻同参数重试一次，与 Qoder 的瞬时自愈同一策略；只有明确的
    // 鉴权失败（401/403）才不重试 —— 那种重试也无意义。
    if (!period && err.code != 401 && err.code != 403) {
        period = QICursorPeriod(token, &err);
    }
    if (!period) { fallback(err.localizedDescription ?: @"Cursor 接口不可用"); return; }
    NSDictionary *plan = period[@"planUsage"] ?: @{};
    double autoPct = QINum(plan[@"autoPercentUsed"]);
    double apiPct = QINum(plan[@"apiPercentUsed"]);
    p.value = QIFormat(autoPct, 1);
    p.unit = @"%";
    p.caption = @"Cursor Models 已用";
    p.remainPercent = MAX(0, MIN(100, 100 - autoPct));
    p.state = QIStateForRemain(p.remainPercent);
    p.note = @"";
    id cycle = period[@"billingCycleEnd"] ?: period[@"billingCycleEndMs"] ?: plan[@"billingCycleEnd"];
    NSString *cycleLabel = [self cursorCycleLabel:cycle];
    NSString *membership = QICursorStoredToken(@"cursorAuth/stripeMembershipType") ?: @"—";
    p.dims = @[
        @[@"Cursor 已用", [NSString stringWithFormat:@"%g%%", autoPct]],
        @[@"Other 已用", [NSString stringWithFormat:@"%g%%", apiPct]],
        @[@"周期重置", cycleLabel],
        @[@"会员档位", membership],
    ];
}

- (NSString *)cursorCycleLabel:(id)cycle {
    NSDate *d = nil;
    if ([cycle isKindOfClass:NSNumber.class] || [cycle isKindOfClass:NSString.class]) {
        double v = QINum(cycle);
        if (v > 1e12) d = [NSDate dateWithTimeIntervalSince1970:v / 1000.0];
        else if (v > 1e9) d = [NSDate dateWithTimeIntervalSince1970:v];
        else if ([cycle isKindOfClass:NSString.class]) {
            NSISO8601DateFormatter *f = [NSISO8601DateFormatter new];
            d = [f dateFromString:(NSString *)cycle];
        }
    } else if ([cycle isKindOfClass:NSDictionary.class]) {
        double sec = QINum(cycle[@"seconds"]);
        if (sec > 0) d = [NSDate dateWithTimeIntervalSince1970:sec];
    }
    if (!d) return @"—";
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"yyyy-MM-dd 重置";
    return [f stringFromDate:d];
}

@end
