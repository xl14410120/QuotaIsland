#import "QIWBCredentials.h"
#import "QICommon.h"   // v1.7.2：QIDouble / QILongLong 等 JSON 安全取值
#import <stdlib.h>

@implementation QIWBCredential
@end

static NSString *const QIAuthDir = @"Library/Application Support/CodeBuddyExtension/Data/Public/auth";

@interface QIWBCredentials ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, QIWBCredential *> *cache;
@property (nonatomic, strong) NSDate *lastImport;
@property (nonatomic, copy) NSString *errorText;
@property (nonatomic, copy) NSString *importedKeyId;
@property (nonatomic, assign) NSUInteger importCount;
@end

@implementation QIWBCredentials

+ (instancetype)shared {
    static QIWBCredentials *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [QIWBCredentials new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _cache = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSString *)authFileForInternational:(BOOL)intl {
    return [[NSHomeDirectory() stringByAppendingPathComponent:QIAuthDir]
        stringByAppendingPathComponent:(intl ? @"workbuddy-desktop-ai.info" : @"workbuddy-desktop.info")];
}

- (long long)modifiedForInternational:(BOOL)intl {
    NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:[self authFileForInternational:intl]
                                                                      error:NULL];
    NSDate *d = a[NSFileModificationDate];
    return d ? (long long)([d timeIntervalSince1970] * 1000.0) : 0;
}

- (nullable NSString *)electronPath {
    NSString *override = [NSUserDefaults.standardUserDefaults stringForKey:@"QI.electronPath.v1"];
    if (override.length && [NSFileManager.defaultManager fileExistsAtPath:override]) return override;
    NSArray *cands = @[
        @"/Applications/WorkBuddy AI.app/Contents/MacOS/Electron",
        @"/Applications/WorkBuddy.app/Contents/MacOS/Electron",
    ];
    for (NSString *p in cands) if ([NSFileManager.defaultManager fileExistsAtPath:p]) return p;
    return nil;
}

/// 以 ELECTRON_RUN_AS_NODE=1 运行只读导入器。无窗口、无 Dock 图标、不启动客户端。
/// token 只在 NSPipe → 内存 NSDictionary 中流转。
- (BOOL)runImporter {
    NSString *electron = [self electronPath];
    NSString *script = [[NSBundle mainBundle].resourcePath stringByAppendingPathComponent:@"wb-credentials.cjs"];
    if (!electron || ![NSFileManager.defaultManager fileExistsAtPath:script]) {
        self.errorText = @"未找到客户端运行时或导入脚本";
        return NO;
    }

    NSMutableDictionary *env = [NSMutableDictionary dictionaryWithDictionary:NSProcessInfo.processInfo.environment];
    for (NSString *k in env.allKeys) {
        if ([k hasPrefix:@"ELECTRON_"] || [k isEqualToString:@"NODE_OPTIONS"] ||
            [k isEqualToString:@"NODE_PATH"]) [env removeObjectForKey:k];
    }
    env[@"ELECTRON_RUN_AS_NODE"] = @"1";

    NSTask *task = [NSTask new];
    task.launchPath = electron;
    task.arguments = @[script];
    task.environment = env;
    NSPipe *outPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    // v1.7.2：旧版给 stderr 接了一个从未被读取的 NSPipe。导入器一旦输出超过
    // 管道缓冲（Node 未捕获异常堆栈、多条告警），子进程会阻塞在 write(2) 永不退出，
    // stdout 不 EOF → 8 秒超时 → 整列凭据降级。改接 nullDevice：同样不写日志，
    // 但内核直接丢弃，永不阻塞。
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];  // 不继承父进程 stdin

    @try { [task launch]; }
    @catch (NSException *ex) {
        self.errorText = [@"导入器启动失败：" stringByAppendingString:ex.reason ?: @"未知"];
        return NO;
    }

    // 与刷新队列同线程，同步等待；8 秒硬超时，失败立即返回。
    // 判定依据是信号量返回值与 stdout 数据，绝不用 task.isRunning：
    // NSTask 在 waitUntilExit 之前 isRunning 可能仍为 YES，会把「数据已读回」误判成超时。
    __block NSData *data = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSData *d = [[outPipe fileHandleForReading] readDataToEndOfFile];
        data = d;
        dispatch_semaphore_signal(sem);
    });
    BOOL timedOut = dispatch_semaphore_wait(
        sem, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC)) != 0;
    if (timedOut) {
        [task terminate];
        [task waitUntilExit];
        self.errorText = @"导入器超时";
        return NO;
    }
    [task waitUntilExit];   // 回收子进程，不留僵尸
    if (!data.length) { self.errorText = @"导入器无输出"; return NO; }
    NSError *e = nil;
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:&e];
    if (![root isKindOfClass:NSDictionary.class]) {
        self.errorText = @"导入器返回无法解析"; return NO;
    }
    if (!QIBoolValue(root[@"ok"])) {
        self.errorText = [NSString stringWithFormat:@"%@", root[@"error"] ?: @"导入失败"];
        return NO;
    }
    NSDictionary *items = root[@"items"];
    if (![items isKindOfClass:NSDictionary.class]) { self.errorText = @"导入结果为空"; return NO; }

    NSUInteger got = 0;
    for (NSString *key in @[@"intl", @"cn"]) {
        NSDictionary *v = items[key];
        if (![v isKindOfClass:NSDictionary.class]) continue;
        NSString *token = v[@"token"]; NSString *uid = v[@"uid"];
        if (![token isKindOfClass:NSString.class] || token.length < 32 ||
            ![uid isKindOfClass:NSString.class] || !uid.length) continue;
        QIWBCredential *c = [QIWBCredential new];
        c.token = token; c.uid = uid;
        c.expiresAt = QIDouble(v[@"expiresAt"]) / 1000.0;   // v1.7.2：NSNull 安全
        c.modified = QILongLong(v[@"modified"]);
        self.cache[key] = c;
        got++;
    }
    if (!got) { self.errorText = @"没有可用凭据"; return NO; }
    self.importedKeyId = [NSString stringWithFormat:@"%@", root[@"keyId"] ?: @""];
    self.lastImport = [NSDate date];
    self.importCount++;
    self.errorText = nil;
    if ([root[@"partial"] isKindOfClass:NSArray.class]) {
        self.errorText = [NSString stringWithFormat:@"部分来源不可用：%@",
                          [root[@"partial"] componentsJoinedByString:@"、"]];
    }
    return YES;
}

- (BOOL)cacheValidForInternational:(BOOL)intl {
    NSString *key = intl ? @"intl" : @"cn";
    QIWBCredential *c = self.cache[key];
    if (!c.token.length || !c.uid.length) return NO;
    if (c.expiresAt > 0 && c.expiresAt - [NSDate.date timeIntervalSince1970] < 3600) return NO;
    if (self.lastImport && [NSDate.date timeIntervalSinceDate:self.lastImport] > 6 * 3600) return NO;
    long long nowMod = [self modifiedForInternational:intl];
    // 导入器用 Math.round(mtimeMs)，Objective-C 用 NSDate 截断，亚毫秒差会让两者差 1ms；
    // 给 2ms 容差，避免每次刷新都白白启动一次 Electron 子进程。
    if (nowMod && c.modified && llabs(nowMod - c.modified) > 2) return NO;
    return YES;
}

- (nullable QIWBCredential *)credentialForInternational:(BOOL)intl {
    @synchronized (self) {
        NSString *key = intl ? @"intl" : @"cn";
        if (![self cacheValidForInternational:intl]) {
            // v1.7.2：缓存已判定失效（临期 / 超 6 小时 / mtime 变化）时先清掉它。
            // 旧版忽略 runImporter 返回值、无条件返回 cache[key]，导入器超时或
            // 无输出时会把刚判为过期的旧 token 交出去，直连必然 401。
            [self.cache removeObjectForKey:key];
            if (![self runImporter]) return nil;
        }
        return self.cache[key];
    }
}

- (void)invalidate {
    @synchronized (self) {
        [self.cache removeAllObjects];
        self.lastImport = nil;
        self.errorText = nil;
    }
}

// v1.7.2：以下公开方法会被主线程（设置窗口/状态栏）与 _queue 刷新同时调用，
// 统一与 credentialForInternational: 共用 @synchronized(self)，避免并发读写
// NSMutableDictionary 触发「collection was mutated while being enumerated」。
- (nullable NSString *)lastError {
    @synchronized (self) { return self.errorText; }
}

- (nullable NSDate *)expiryDateForInternational:(BOOL)intl {
    @synchronized (self) {
        QIWBCredential *c = self.cache[intl ? @"intl" : @"cn"];
        return c.expiresAt > 0 ? [NSDate dateWithTimeIntervalSince1970:c.expiresAt] : nil;
    }
}

- (NSString *)statusText {
    @synchronized (self) {
        QIWBCredential *i = self.cache[@"intl"], *c = self.cache[@"cn"];
        if (!i && !c) return [NSString stringWithFormat:@"未导入 · %@", self.errorText ?: @"等待刷新"];
        NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"yyyy-MM-dd";
        NSMutableArray *parts = [NSMutableArray array];
        if (i) [parts addObject:[NSString stringWithFormat:@"国际版有效期至 %@",
                                 [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:i.expiresAt]]]];
        if (c) [parts addObject:[NSString stringWithFormat:@"国内版有效期至 %@",
                                 [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:c.expiresAt]]]];
        NSString *s = [parts componentsJoinedByString:@" · "];
        if (self.errorText.length) s = [s stringByAppendingFormat:@" · %@", self.errorText];
        return s;
    }
}

- (NSDictionary *)diagnostics {
    @synchronized (self) {
        QIWBCredential *i = self.cache[@"intl"], *c = self.cache[@"cn"];
        return @{
            @"intlTokenLen": @(i.token.length), @"cnTokenLen": @(c.token.length),
            @"intlUidLen": @(i.uid.length), @"cnUidLen": @(c.uid.length),
            @"intlExpiresAt": @(i.expiresAt), @"cnExpiresAt": @(c.expiresAt),
            @"keyId": self.importedKeyId ?: @"", @"importCount": @(self.importCount),
            @"lastError": self.errorText ?: @"",
        };
    }
}

@end
