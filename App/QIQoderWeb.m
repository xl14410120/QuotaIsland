#import "QIQoderWeb.h"
#import "QICommon.h"   // v1.7.2：JSON 类型安全取值 + 节流辅助
#import <CommonCrypto/CommonCrypto.h>
#import <Security/Security.h>
#import <sqlite3.h>
#import <sys/stat.h>

static NSString *const QIQoderUsageURL = @"https://qoder.com.cn/api/v2/me/usages/big_model_credits";
static NSString *const QIChromeService  = @"Chrome Safe Storage";
static NSString *const QIChromeAccount  = @"Chrome";
static double const QINeverSentinel = 253402214400000.0;   // 9999-12-31 哨兵：无固定到期

static NSString *QIQoderKeyPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/QuotaIsland/chrome-storage-key"];
}
static NSString *QIChromeCookiePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/Google/Chrome/Default/Cookies"];
}
static NSError *QIQWError(NSString *msg) {
    return [NSError errorWithDomain:@"QIQoderWeb" code:1
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static void QIQWFreeKeychainContent(void *p) {
    if (p) SecKeychainItemFreeContent(NULL, p);
}
#pragma clang diagnostic pop

#pragma mark - 一次性授权（仅用户主动触发）

@implementation QIQoderWeb

+ (BOOL)authorizeInteractively:(NSError **)error {
    // 显式打开交互：静默路径里 QIKeychain 会临时关掉它，这里必须恢复。
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    SecKeychainSetUserInteractionAllowed(YES);
    UInt32 len = 0; void *data = NULL;
    const char *svc = QIChromeService.UTF8String, *acct = QIChromeAccount.UTF8String;
    OSStatus st = SecKeychainFindGenericPassword(NULL, (UInt32)strlen(svc), svc,
                                                 (UInt32)strlen(acct), acct,
                                                 &len, &data, NULL);
#pragma clang diagnostic pop
    if (st != errSecSuccess || !data || !len) {
        QIQWFreeKeychainContent(data);
        if (error) *error = QIQWError([NSString stringWithFormat:
            @"未获得 Chrome 钥匙串授权（OSStatus %d）", (int)st]);
        return NO;
    }
    NSData *pwData = [NSData dataWithBytes:data length:len];
    QIQWFreeKeychainContent(data);
    NSString *pw = [[NSString alloc] initWithData:pwData encoding:NSUTF8StringEncoding];
    pw = [pw stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    if (!pw.length) {
        if (error) *error = QIQWError(@"Chrome 钥匙串主密钥为空");
        return NO;
    }
    NSString *path = QIQoderKeyPath();
    NSString *dir = [path stringByDeletingLastPathComponent];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:NULL];
    NSError *wErr = nil;
    if (![pw writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&wErr]) {
        if (error) *error = QIQWError([NSString stringWithFormat:@"主密钥落盘失败：%@",
                                       wErr.localizedDescription]);
        return NO;
    }
    chmod(path.fileSystemRepresentation, 0600);   // 只本机当前用户可读
    return YES;
}

+ (void)adoptSessionCookieHeader:(NSString *)header expiry:(NSDate *)expiry {
    if (![header containsString:@"qoder_session_cookie="]) return;
    QIQWWriteCache(header, expiry);
}

+ (NSString *)probeCurrentCookieHeader {
    NSError *e = nil; NSDate *exp = nil; NSString *src = nil;
    return QIQWCookieHeader(&e, &exp, &src);
}

+ (NSString *)sessionStatusText {
    NSString *path = QIQoderKeyPath();
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        return @"未授权 · 需重新授权一次 Chrome 会话";
    }
    NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    NSNumber *mode = a[NSFilePosixPermissions];
    BOOL safe = mode && ([mode unsignedShortValue] & 0077) == 0;
    return [NSString stringWithFormat:@"已授权 · 主密钥 %lu 字节 · 权限 %@",
            (unsigned long)[[NSData dataWithContentsOfFile:path] length],
            safe ? @"0600" : @"异常"];
}

#pragma mark - Cookie 解密

/// Chrome macOS v10：key = PBKDF2-HMAC-SHA1(password, "saltysalt", 1003, 16B)，
/// IV = 16 个空格，AES-128-CBC + PKCS7。本机实测迭代数为 1003（不是常见的 1000）。
/// 新版 Chromium 在明文前加 32 字节 SHA256(host_key) 域绑定前缀，需剥离。
static NSString *QIQWDecrypt(NSData *blob, NSData *masterKey) {
    if (blob.length < 19 || memcmp(blob.bytes, "v10", 3) != 0) return nil;
    const uint8_t *ct = (const uint8_t *)blob.bytes + 3;
    size_t ctLen = blob.length - 3;
    if (ctLen % 16 != 0) return nil;

    uint8_t key[16];
    // 主密钥已是 PBKDF2 派生后的 16 字节结果？不是——文件里存的是钥匙串里的原始口令。
    // 这里做派生，salt/迭代与 Chrome 一致。
    static const uint8_t salt[] = "saltysalt";
    int kr = CCKeyDerivationPBKDF(kCCPBKDF2,
                                  masterKey.bytes, masterKey.length,
                                  salt, sizeof(salt) - 1,
                                  kCCPRFHmacAlgSHA1, 1003,
                                  key, sizeof(key));
    if (kr != kCCSuccess) return nil;
    uint8_t iv[16]; memset(iv, ' ', sizeof(iv));

    size_t outCap = ctLen + kCCBlockSizeAES128;
    NSMutableData *out = [NSMutableData dataWithLength:outCap];
    size_t moved = 0;
    CCCryptorStatus cs = CCCrypt(kCCDecrypt, kCCAlgorithmAES128, kCCOptionPKCS7Padding,
                                 key, sizeof(key), iv,
                                 ct, ctLen, out.mutableBytes, outCap, &moved);
    if (cs != kCCSuccess || moved == 0) return nil;
    [out setLength:moved];

    const uint8_t *p = out.bytes;
    if (moved > 32) {
        BOOL headBinary = NO, tailPrintable = YES;
        for (size_t i = 0; i < 32; i++) if (p[i] < 32 || p[i] > 126) { headBinary = YES; break; }
        for (size_t i = 32; i < moved; i++) if (p[i] < 32 || p[i] >= 127) { tailPrintable = NO; break; }
        if (headBinary && tailPrintable) {
            out = [NSMutableData dataWithBytes:p + 32 length:moved - 32];
        }
    }
    NSString *s = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding];
    return s.length ? s : nil;
}

#pragma mark - v1.8.0 会话自缓存（Chrome 客户端到期后的兜底）

/// 官网会话 Cookie 是一次性 7 天 Max-Age（阿里云 SSO 登录后签发），实测不存在
/// 静默续期：API / 页面加载 / 跨域链都不重发。Chrome 客户端到期即删除 Cookie 行，
/// 但服务端会话可能仍存活。App 把解密后的 Cookie 缓存到自己的 0600 文件，
/// Chrome 不可用 / 已过期时用缓存继续实测，避免「假死」；401 即清除缓存。
static NSString *QIQWSessionCachePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/QuotaIsland/qoder-web-session"];
}

static void QIQWWriteCache(NSString *header, NSDate *chromeExpiry) {
    NSDictionary *obj = @{ @"cookie": header,
                           @"chromeExpires": chromeExpiry ? @([chromeExpiry timeIntervalSince1970]) : @0,
                           @"savedAt": @([[NSDate date] timeIntervalSince1970]) };
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL];
    if (!d) return;
    NSString *path = QIQWSessionCachePath();
    [NSFileManager.defaultManager createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                            withIntermediateDirectories:YES attributes:nil error:NULL];
    [d writeToFile:path atomically:YES];
    chmod(path.fileSystemRepresentation, 0600);   // 与主密钥同级保护
}

static NSString *QIQWReadCache(NSDate **chromeExpiry) {
    NSData *d = [NSData dataWithContentsOfFile:QIQWSessionCachePath()];
    if (!d.length) return nil;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    if (![j isKindOfClass:NSDictionary.class]) return nil;
    NSString *c = j[@"cookie"];
    if (![c isKindOfClass:NSString.class] || ![c containsString:@"qoder_session_cookie="]) return nil;
    double e = [j[@"chromeExpires"] isKindOfClass:NSNumber.class] ? [j[@"chromeExpires"] doubleValue] : 0;
    if (chromeExpiry) *chromeExpiry = e > 0 ? [NSDate dateWithTimeIntervalSince1970:e] : nil;
    return c;
}

static void QIQWClearCache(void) {
    [NSFileManager.defaultManager removeItemAtPath:QIQWSessionCachePath() error:NULL];
}

/// v1.8.0：被服务端 401 拒绝过的会话值。App 内续期窗口登录后，Chrome 里的旧
/// 副本可能已被服务端吊销但客户端尚未到期——若仍「Chrome 优先」会拿死值反复
/// 401 并误清新缓存。记 rejected 值：Chrome/缓存副本等于它即视为不可用；
/// 用户日后在 Chrome 重新登录（值变化）或任一次 200 即恢复信任。
static NSString *QIQWRejectedSession = nil;

static NSString *QIQWSessionValue(NSString *header) {
    NSRange r = [header rangeOfString:@"qoder_session_cookie="];
    if (r.location == NSNotFound) return nil;
    NSString *tail = [header substringFromIndex:NSMaxRange(r)];
    NSRange semi = [tail rangeOfString:@";"];
    return semi.location == NSNotFound ? tail : [tail substringToIndex:semi.location];
}

static NSString *QIQWChromeCookieHeader(NSError **error, NSDate **cookieExpiry);

/// 优先 Chrome 当前 Cookie（自动跟随用户重新登录）；Chrome 解密失败 / 缺失 /
/// 客户端已过期 / 值已被服务端拒绝时退回自缓存继续实测。只读 Chrome，绝不写 Chrome。
static NSString *QIQWCookieHeader(NSError **error, NSDate **cookieExpiry, NSString **source) {
    NSError *chromeErr = nil;
    NSDate *chromeExp = nil;
    NSString *chrome = QIQWChromeCookieHeader(&chromeErr, &chromeExp);
    BOOL chromeFresh = chrome && (!chromeExp || [chromeExp timeIntervalSinceNow] > 0);
    if (chromeFresh && QIQWRejectedSession &&
        [QIQWSessionValue(chrome) isEqualToString:QIQWRejectedSession])
        chromeFresh = NO;   // Chrome 副本已被服务端吊销，让位给缓存
    if (chromeFresh) {
        QIQWWriteCache(chrome, chromeExp);
        if (cookieExpiry) *cookieExpiry = chromeExp;
        if (source) *source = @"chrome";
        return chrome;
    }
    NSDate *cacheExp = nil;
    NSString *cache = QIQWReadCache(&cacheExp);
    if (cache && !(QIQWRejectedSession &&
                   [QIQWSessionValue(cache) isEqualToString:QIQWRejectedSession])) {
        if (cookieExpiry) *cookieExpiry = cacheExp ?: chromeExp;
        if (source) *source = @"cache";
        return cache;
    }
    if (error) *error = chromeErr ?: QIQWError(@"无可用 Qoder 官网会话 · 请在浏览器登录一次");
    return nil;
}

/// 读 Chrome Cookies，按「精确域优先、父域兜底」去重，返回拼好的 Cookie header。
/// 不写、不解锁 Chrome，只读；主密钥来自本 App 自己的 0600 文件。
static NSString *QIQWChromeCookieHeader(NSError **error, NSDate **cookieExpiry) {
    // 自检钩子：模拟 Chrome 不可用（客户端到期删除 Cookie 行的间隙），验证自缓存兜底。
    if (getenv("QI_TEST_QODER_CHROME_OFF")) {
        if (error) *error = QIQWError(@"未授权 Chrome 会话 · 需显式授权一次");
        return nil;
    }
    NSString *keyPath = QIQoderKeyPath();
    NSData *master = [NSData dataWithContentsOfFile:keyPath];
    if (!master.length) {
        if (error) *error = QIQWError(@"未授权 Chrome 会话 · 需显式授权一次");
        return nil;
    }
    NSString *dbPath = QIChromeCookiePath();
    if (![NSFileManager.defaultManager fileExistsAtPath:dbPath]) {
        if (error) *error = QIQWError(@"未找到 Chrome 默认配置 Cookies");
        return nil;
    }
    sqlite3 *db = NULL;
    // 先普通只读（能读到 WAL 里的最新 Cookie），失败再退回 immutable。
    int rc = sqlite3_open_v2(dbPath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc != SQLITE_OK && db) { sqlite3_close(db); db = NULL; }
    if (!db) {
        NSString *uri = [NSString stringWithFormat:@"file:%@?immutable=1",
                         [dbPath stringByReplacingOccurrencesOfString:@" " withString:@"%20"]];
        rc = sqlite3_open_v2(uri.UTF8String, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, NULL);
    }
    if (rc != SQLITE_OK || !db) {
        if (error) *error = QIQWError(@"无法只读打开 Chrome Cookies");
        if (db) sqlite3_close(db);
        return nil;
    }

    const char *sql =
        "SELECT name, encrypted_value, expires_utc FROM cookies "
        "WHERE host_key IN ('.qoder.com.cn','.qoder.cn') "
        "ORDER BY CASE host_key WHEN '.qoder.com.cn' THEN 0 ELSE 1 END";
    sqlite3_stmt *st = NULL;
    NSMutableDictionary<NSString *, NSString *> *jar = [NSMutableDictionary dictionary];
    if (sqlite3_prepare_v2(db, sql, -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            const unsigned char *n = sqlite3_column_text(st, 0);
            if (!n) continue;
            NSString *name = [NSString stringWithUTF8String:(const char *)n];
            NSData *blob = [NSData dataWithBytes:sqlite3_column_blob(st, 1)
                                          length:(NSUInteger)sqlite3_column_bytes(st, 1)];
            NSString *v = QIQWDecrypt(blob, master);
            if (v.length && !jar[name]) jar[name] = v;
            if ([name isEqualToString:@"qoder_session_cookie"] && cookieExpiry) {
                sqlite3_int64 exp = sqlite3_column_int64(st, 2);
                if (exp > 0) {
                    // Chrome 时间戳：自 1601-01-01 起的微秒
                    NSTimeInterval t = (double)exp / 1000000.0 - 11644473600.0;
                    *cookieExpiry = [NSDate dateWithTimeIntervalSince1970:t];
                }
            }
        }
        sqlite3_finalize(st);
    }
    sqlite3_close(db);

    if (!jar[@"qoder_session_cookie"]) {
        if (error) *error = QIQWError(@"会话 Cookie 解密失败 · 可能需重新授权 Chrome");
        return nil;
    }
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *k in jar) [parts addObject:[NSString stringWithFormat:@"%@=%@", k, jar[k]]];
    return [parts componentsJoinedByString:@"; "];
}

#pragma mark - 取数

+ (NSDictionary *)fetchPackageUsage:(NSError **)error {
    NSDate *cookieExpiry = nil;
    NSString *cookieSource = nil;
    NSString *cookie = QIQWCookieHeader(error, &cookieExpiry, &cookieSource);
    if (!cookie) return nil;

    NSURL *url = [NSURL URLWithString:QIQoderUsageURL];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:12];
    req.HTTPMethod = @"GET";
    [req setValue:cookie forHTTPHeaderField:@"Cookie"];
    [req setValue:@"application/json, text/plain, */*" forHTTPHeaderField:@"Accept"];
    [req setValue:@"https://qoder.com.cn/account/usage" forHTTPHeaderField:@"Referer"];
    [req setValue:@"XMLHttpRequest" forHTTPHeaderField:@"x-requested-with"];
    [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                   "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        forHTTPHeaderField:@"User-Agent"];

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 12;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *body = nil; __block NSInteger status = 0; __block NSError *netErr = nil;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
        completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            body = d; netErr = e;
            status = [r isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)r statusCode] : 0;
            dispatch_semaphore_signal(sem);
        }];
    [task resume];
    // v1.7.2：超时后回调块可能仍在另一个线程写 body / status / netErr，直接读
    // 这三个 __block 槽位是数据竞争（能撞出 objc_storeStrong 释放竞态）。
    // 必须按 wait 返回值区分「已同步拿到结果」与「超时」，超时路径不再读槽位。
    long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)));
    [session invalidateAndCancel];
    if (waited != 0) {
        if (error) *error = QIQWError(@"官网请求超时（15 秒无响应）");
        return nil;
    }
    if (netErr) {
        if (error) *error = QIQWError([NSString stringWithFormat:@"官网请求失败：%@",
                                       netErr.localizedDescription]);
        return nil;
    }
    if (status == 401 || status == 403) {
        // 记录被拒绝的值；缓存若与它同值一并清除，若不同（App 内续期刚收割的
        // 新会话）则保留，下轮让位逻辑会优先用它。
        QIQWRejectedSession = QIQWSessionValue(cookie);
        NSDate *ce = nil;
        NSString *cached = QIQWReadCache(&ce);
        if (cached && [QIQWSessionValue(cached) isEqualToString:QIQWRejectedSession])
            QIQWClearCache();
        if (error) *error = QIQWError(@"官网会话已失效 · 点击卡片或菜单登录续期");
        return nil;
    }
    if (status == 200) QIQWRejectedSession = nil;   // 会话被服务端接受，恢复信任
    if (status != 200 || !body.length) {
        if (error) *error = QIQWError([NSString stringWithFormat:@"官网返回 HTTP %ld", (long)status]);
        return nil;
    }
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    if (![j isKindOfClass:NSDictionary.class]) {
        if (error) *error = QIQWError(@"官网返回无法解析");
        return nil;
    }
    NSDictionary *rp = j[@"resource_package_quota"];
    NSDictionary *sum = rp[@"quota_summary"];
    NSArray *detail = rp[@"quota_detail"];
    if (![sum isKindOfClass:NSDictionary.class] || ![detail isKindOfClass:NSArray.class]) {
        if (error) *error = QIQWError(@"官网返回缺少逐包额度字段");
        return nil;
    }
    // v1.7.2：缺失字段 QIDouble 会给 0，0+0=0 会「通过」闭合校验并显示假的 0 积分。
    // 先要求三个额度字段真实存在且总量为正，再谈闭合。
    if (!QIHasNumber(sum[@"used_value"]) || !QIHasNumber(sum[@"limit_value"]) ||
        !QIHasNumber(sum[@"remaining_value"])) {
        if (error) *error = QIQWError(@"官网额度字段缺失 · 拒绝写入");
        return nil;
    }
    double used = QIDouble(sum[@"used_value"]);
    double total = QIDouble(sum[@"limit_value"]);
    double rem = QIDouble(sum[@"remaining_value"]);
    double pct = QIDouble(sum[@"usage_percentage"]);
    // 与 SDK 通道同一套数值闭合校验：不闭合就拒绝写入，绝不把缺失字段当 0。
    if (fabs(used + rem - total) > 1e-6 || used < 0 || rem < 0 || total <= 0) {
        if (error) *error = QIQWError(@"官网数值不闭合 · 拒绝写入");
        return nil;
    }

    NSDate *nearest = nil;
    NSInteger activeCount = 0, soonCount = 0;
    double soonCredits = 0;
    for (NSDictionary *x in detail) {
        if (![x isKindOfClass:NSDictionary.class] || !QIBoolValue(x[@"is_active"])) continue;
        activeCount++;
        double exp = QIDouble(x[@"expires_at"]);   // 毫秒
        if (exp <= 0 || exp >= QINeverSentinel) continue;   // 0 / 哨兵 = 无固定到期
        NSDate *d = [NSDate dateWithTimeIntervalSince1970:exp / 1000.0];
        NSTimeInterval left = [d timeIntervalSinceNow];
        if (left <= 0) continue;                       // 已过期的包不计入「最近到期」
        if (!nearest || [d compare:nearest] == NSOrderedAscending) nearest = d;
        if (left <= 7 * 86400) {
            soonCount++;
            soonCredits += QIDouble(x[@"remaining_value"]);
        }
    }
    return @{ @"ok": @YES,
              @"packageCount": @(activeCount),
              @"nearestExpiry": nearest ?: [NSNull null],
              @"soonCount": @(soonCount),
              @"soonCredits": @(soonCredits),
              @"used": @(used), @"total": @(total),
              @"remaining": @(rem), @"percentage": @(pct),
              @"cookieExpires": cookieExpiry ?: [NSNull null],
              @"cookieSource": cookieSource ?: @"chrome",   // v1.8.0：chrome / cache，供诊断
              @"detail": detail };   // v1.6.3：逐包原样透出，供到期明细聚合（不新增请求）
}

@end
