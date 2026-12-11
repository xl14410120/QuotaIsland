#import "QIQoderIntlWeb.h"
#import <CommonCrypto/CommonCrypto.h>
#import <sqlite3.h>
#import <sys/stat.h>

static NSString *const QIQIUsageURL = @"https://qoder.com/api/v2/me/usages/big_model_credits";
static NSString *const QIQIReferer  = @"https://qoder.com/account/usage";
// 实测 302：qoder.com/account/usage -> /users/sign-in?oauth_callback=.../account/usage
static NSString *const QIQILoginURL = @"https://qoder.com/users/sign-in?oauth_callback=https%3A%2F%2Fqoder.com%2Faccount%2Fusage";
static double const QIQINeverSentinel = 253402214400000.0;   // 9999-12-31：无固定到期

static NSError *QIQIError(NSString *m) {
    return [NSError errorWithDomain:@"QIQoderIntlWeb" code:1
                           userInfo:@{NSLocalizedDescriptionKey:m}];
}

static NSString *QIQIKeyPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/QuotaIsland/chrome-storage-key"];
}
static NSString *QIQICookiePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/Google/Chrome/Default/Cookies"];
}

#pragma mark - Cookie 解密（与 QIQoderWeb 同一套 v10 算法，域限定 .qoder.com）

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static NSString *QIQIDecrypt(NSData *blob, NSData *masterKey) {
    if (blob.length < 19 || memcmp(blob.bytes, "v10", 3) != 0) return nil;
    const uint8_t *ct = (const uint8_t *)blob.bytes + 3;
    size_t ctLen = blob.length - 3;
    if (ctLen % 16 != 0) return nil;
    uint8_t key[16];
    static const uint8_t salt[] = "saltysalt";
    int kr = CCKeyDerivationPBKDF(kCCPBKDF2, masterKey.bytes, masterKey.length,
                                  salt, sizeof(salt) - 1, kCCPRFHmacAlgSHA1, 1003,
                                  key, sizeof(key));
    if (kr != kCCSuccess) return nil;
    uint8_t iv[16]; memset(iv, ' ', sizeof(iv));
    size_t outCap = ctLen + kCCBlockSizeAES128;
    NSMutableData *out = [NSMutableData dataWithLength:outCap];
    size_t moved = 0;
    CCCryptorStatus cs = CCCrypt(kCCDecrypt, kCCAlgorithmAES128, kCCOptionPKCS7Padding,
                                 key, sizeof(key), iv, ct, ctLen, out.mutableBytes, outCap, &moved);
    if (cs != kCCSuccess || moved == 0) return nil;
    [out setLength:moved];
    const uint8_t *p = out.bytes;
    if (moved > 32) {
        BOOL headBinary = NO, tailPrintable = YES;
        for (size_t i = 0; i < 32; i++) if (p[i] < 32 || p[i] > 126) { headBinary = YES; break; }
        for (size_t i = 32; i < moved; i++) if (p[i] < 32 || p[i] >= 127) { tailPrintable = NO; break; }
        if (headBinary && tailPrintable)
            out = [NSMutableData dataWithBytes:p + 32 length:moved - 32];
    }
    NSString *s = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding];
    return s.length ? s : nil;
}
#pragma clang diagnostic pop

/// 只读 Chrome 拿 qoder_session_cookie（国际站）。严格限定 host_key IN ('.qoder.com','qoder.com')，
/// 不用 LIKE '%qoder%'，避免混进 .qoder.com.cn 中国站同名 Cookie（跨站串号）。
static NSString *QIQISessionCookie(NSDate **expiry) {
    NSString *keyPath = QIQIKeyPath();
    NSData *master = [NSData dataWithContentsOfFile:keyPath];
    if (!master.length) return nil;
    NSString *dbPath = QIQICookiePath();
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:dbPath]) return nil;

    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(dbPath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc != SQLITE_OK && db) { sqlite3_close(db); db = NULL; }
    if (!db) {
        NSString *uri = [NSString stringWithFormat:@"file:%@?immutable=1",
                         [dbPath stringByReplacingOccurrencesOfString:@" " withString:@"%20"]];
        rc = sqlite3_open_v2(uri.UTF8String, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, NULL);
    }
    if (rc != SQLITE_OK || !db) { if (db) sqlite3_close(db); return nil; }

    const char *sql = "SELECT name, encrypted_value, expires_utc FROM cookies "
                      "WHERE host_key IN ('.qoder.com','qoder.com') "
                      "ORDER BY CASE host_key WHEN '.qoder.com' THEN 0 ELSE 1 END";
    sqlite3_stmt *st = NULL;
    NSString *session = nil;
    if (sqlite3_prepare_v2(db, sql, -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            const unsigned char *n = sqlite3_column_text(st, 0);
            if (!n) continue;
            NSString *name = [NSString stringWithUTF8String:(const char *)n];
            if (![name isEqualToString:@"qoder_session_cookie"]) continue;
            NSData *blob = [NSData dataWithBytes:sqlite3_column_blob(st, 1)
                                          length:(NSUInteger)sqlite3_column_bytes(st, 1)];
            NSString *v = QIQIDecrypt(blob, master);
            if (!v.length) continue;
            session = v;   // .qoder.com 优先，精确域命中即停（同名不覆盖）
            sqlite3_int64 e = sqlite3_column_int64(st, 2);
            if (e > 0 && expiry)
                *expiry = [NSDate dateWithTimeIntervalSince1970:
                           (double)e / 1000000.0 - 11644473600.0];
            break;
        }
        sqlite3_finalize(st);
    }
    sqlite3_close(db);
    return session;
}

@implementation QIQoderIntlWeb

+ (NSURL *)reloginURL { return [NSURL URLWithString:QIQILoginURL]; }

#pragma mark - 状态诊断

+ (NSString *)sessionStatusText {
    NSString *path = QIQIKeyPath();
    if (![NSFileManager.defaultManager fileExistsAtPath:path])
        return @"未授权 · 需授权 Chrome 会话";
    NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    NSNumber *mode = a[NSFilePosixPermissions];
    BOOL safe = mode && ([mode unsignedShortValue] & 0077) == 0;
    NSString *cookie = QIQISessionCookie(nil);
    return [NSString stringWithFormat:@"主密钥 %lu 字节 · 权限 %@ · 国际站会话 %@",
            (unsigned long)[[NSData dataWithContentsOfFile:path] length],
            safe ? @"0600" : @"异常", cookie.length ? @"已找到" : @"未找到"];
}

#pragma mark - 取数

+ (NSDictionary *)fetchUsage:(NSError **)error {
    // v1.8.10：自检钩子，模拟官网会话失效以验证 SDK 兜底分支（生产无此变量）。
    if (getenv("QI_TEST_QODER_INTL_WEB_FAIL")) {
        if (error) *error = QIQIError(@"国际站会话已失效 · 请在 qoder.com 重新登录");
        return nil;
    }
    NSDate *cookieExpiry = nil;
    NSString *session = QIQISessionCookie(&cookieExpiry);
    if (!session.length) {
        if (error) *error = QIQIError(@"未找到国际站会话 · 请在 qoder.com 登录一次");
        return nil;
    }
    // 只发一个 Cookie（实测最小集即可 200），杜绝跨站 Cookie 混发。
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:QIQIUsageURL]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12];
    req.HTTPMethod = @"GET";
    [req setValue:[NSString stringWithFormat:@"qoder_session_cookie=%@", session]
        forHTTPHeaderField:@"Cookie"];
    [req setValue:@"application/json, text/plain, */*" forHTTPHeaderField:@"Accept"];
    [req setValue:QIQIReferer forHTTPHeaderField:@"Referer"];
    [req setValue:@"XMLHttpRequest" forHTTPHeaderField:@"x-requested-with"];
    [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                  "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        forHTTPHeaderField:@"User-Agent"];

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 12;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *body = nil; __block NSInteger status = 0; __block NSError *netErr = nil;
    NSURLSessionDataTask *task = [sess dataTaskWithRequest:req
        completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            body = d; netErr = e;
            status = [r isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)r statusCode] : 0;
            dispatch_semaphore_signal(sem);
        }];
    [task resume];
    long waited = dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)));
    [sess invalidateAndCancel];
    if (waited != 0) { if (error) *error = QIQIError(@"官网请求超时"); return nil; }
    if (netErr) { if (error) *error = QIQIError(netErr.localizedDescription ?: @"网络错误"); return nil; }
    if (status == 401 || status == 403) {
        if (error) *error = QIQIError(@"国际站会话已失效 · 请在 qoder.com 重新登录");
        return nil;
    }
    if (status != 200 || !body.length) {
        if (error) *error = QIQIError([NSString stringWithFormat:@"官网返回 HTTP %ld", (long)status]);
        return nil;
    }
    // v1.8.10：解析与网络解耦，fetchUsage 只负责取 body，再补上 cookie 诊断字段。
    NSMutableDictionary *parsed = [[self parseUsageData:body error:error] mutableCopy];
    if (!parsed) return nil;
    [parsed setObject:cookieExpiry ?: [NSNull null] forKey:@"cookieExpires"];
    [parsed setObject:@"chrome" forKey:@"cookieSource"];
    return parsed;
}

/// v1.8.10：纯解析（不依赖网络/Cookie），供探针用 fixture 覆盖各边界。
+ (nullable NSDictionary *)parseUsageData:(NSData *)data error:(NSError **)error {
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![j isKindOfClass:NSDictionary.class]) {
        if (error) *error = QIQIError(@"官网返回无法解析"); return nil;
    }
    // v1.8.16 诊断：只打印四个桶的数值字段定位不闭合来源，不输出 Cookie / 明细原文。
    if (getenv("QI_DUMP_QODER_INTL")) {
        NSDictionary *dTotal = QIDict(QIDict(j[@"total_quota"])[@"quota_summary"]);
        NSDictionary *dPlan  = QIDict(QIDict(j[@"plan_quota"])[@"quota_summary"]);
        NSDictionary *dRp    = QIDict(QIDict(j[@"resource_package_quota"])[@"quota_summary"]);
        NSDictionary *dDed   = QIDict(QIDict(j[@"dedicated_resource_package_quota"])[@"quota_summary"]);
        printf("[qoder-intl raw] total used=%.1f limit=%.1f rem=%.1f | plan used=%.1f limit=%.1f rem=%.1f | rp used=%.1f limit=%.1f rem=%.1f | ded used=%.1f limit=%.1f rem=%.1f | tkeys=%s pkeys=%s\n",
               QIDouble(dTotal[@"used_value"]), QIDouble(dTotal[@"limit_value"]), QIDouble(dTotal[@"remaining_value"]),
               QIDouble(dPlan[@"used_value"]), QIDouble(dPlan[@"limit_value"]), QIDouble(dPlan[@"remaining_value"]),
               QIDouble(dRp[@"used_value"]), QIDouble(dRp[@"limit_value"]), QIDouble(dRp[@"remaining_value"]),
               QIDouble(dDed[@"used_value"]), QIDouble(dDed[@"limit_value"]), QIDouble(dDed[@"remaining_value"]),
               [[[dTotal allKeys] sortedArrayUsingSelector:@selector(compare:)] description].UTF8String ?: "-",
               [[[dPlan allKeys] sortedArrayUsingSelector:@selector(compare:)] description].UTF8String ?: "-");
        fflush(stdout);
    }

    NSDictionary *totalQ = QIDict(j[@"total_quota"]);
    NSDictionary *totalSum = QIDict(totalQ[@"quota_summary"]);
    NSDictionary *rp = QIDict(j[@"resource_package_quota"]);
    NSDictionary *rpSum = QIDict(rp[@"quota_summary"]);
    NSArray *detail = QIArray(rp[@"quota_detail"]);
    NSDictionary *planQ = QIDict(j[@"plan_quota"]);
    NSDictionary *planSum = QIDict(planQ[@"quota_summary"]);
    // v1.8.10：官网共 4 个额度桶——plan / resource_package / dedicated / total。
    // 此前漏了 dedicated（专用资源包），一旦非 0，plan+rp!=total 会整列拒绝写入。
    NSDictionary *dedQ = QIDict(j[@"dedicated_resource_package_quota"]);
    NSDictionary *dedSum = QIDict(dedQ[@"quota_summary"]);
    if (!totalSum || !rpSum || !detail || !planSum) {
        if (error) *error = QIQIError(@"官网返回缺少额度字段"); return nil;
    }
    // 四个字段必须真实存在（不能把缺失当 0 通过闭合）。dedicated 允许缺省（老账号无此桶）。
    if (!QIHasNumber(totalSum[@"used_value"]) || !QIHasNumber(totalSum[@"limit_value"]) ||
        !QIHasNumber(totalSum[@"remaining_value"]) ||
        !QIHasNumber(rpSum[@"used_value"]) || !QIHasNumber(rpSum[@"limit_value"]) ||
        !QIHasNumber(rpSum[@"remaining_value"]) ||
        !QIHasNumber(planSum[@"used_value"]) || !QIHasNumber(planSum[@"limit_value"]) ||
        !QIHasNumber(planSum[@"remaining_value"])) {
        if (error) *error = QIQIError(@"官网额度字段缺失 · 拒绝写入"); return nil;
    }
    double tUsed = QIDouble(totalSum[@"used_value"]), tTotal = QIDouble(totalSum[@"limit_value"]),
           tRem = QIDouble(totalSum[@"remaining_value"]);
    if (fabs(tUsed + tRem - tTotal) > 1e-6 || tUsed < 0 || tRem < 0 || tTotal <= 0) {
        if (error) *error = QIQIError(@"总可用数值不闭合 · 拒绝写入"); return nil;
    }
    // v1.8.8：官网 remaining 是权威值，limit 是总额度；此前把 limit 当剩余，消耗后仍显示满额。
    // v1.8.10：闭合必须纳入 dedicated；各桶剩余不得为负（一负一正抵消会骗过闭合）。
    double planRem = QIDouble(planSum[@"remaining_value"]);
    double rpRem = QIDouble(rpSum[@"remaining_value"]);
    double dedRem = dedSum && QIHasNumber(dedSum[@"remaining_value"])
                    ? QIDouble(dedSum[@"remaining_value"]) : 0;
    double planUsed = QIDouble(planSum[@"used_value"]), planTotal = QIDouble(planSum[@"limit_value"]);
    double rpUsed = QIDouble(rpSum[@"used_value"]), rpTotal = QIDouble(rpSum[@"limit_value"]);
    // v1.8.16：实测账号可能没有套餐桶（plan limit=0），全部额度在资源包桶。
    // 此时 planTotal<=0 是合法结构，不是数据错误；只要求「存在的桶各自闭合」
    // 且「各桶剩余之和 == 总剩余」。空桶（limit=0 且 used=0 且 rem=0）跳过自闭合。
    BOOL planEmpty = (planTotal == 0 && planUsed == 0 && planRem == 0);
    BOOL rpEmpty = (rpTotal == 0 && rpUsed == 0 && rpRem == 0);
    BOOL bucketsClosed = YES;
    if (!planEmpty && fabs(planUsed + planRem - planTotal) > 1e-6) bucketsClosed = NO;
    if (!rpEmpty && fabs(rpUsed + rpRem - rpTotal) > 1e-6) bucketsClosed = NO;
    if (planRem < 0 || rpRem < 0 || dedRem < 0 || planUsed < 0 || rpUsed < 0 ||
        (!planEmpty && planTotal <= 0) || (!rpEmpty && rpTotal < 0) ||
        !bucketsClosed || fabs(planRem + rpRem + dedRem - tRem) > 1e-6) {
        if (error) *error = QIQIError(@"分桶剩余与总剩余不闭合 · 拒绝写入"); return nil;
    }

    // v1.8.8：套餐月度配额刷新日（顶层 nextResetAt），与资源包失效日是两类事件。
    // v1.8.10：兼容秒/毫秒两种时间单位；早于当前时刻的刷新日视为字段滞后，不展示。
    NSDate *planReset = nil;
    double resetRaw = QIDouble(j[@"nextResetAt"]);
    if (resetRaw > 0 && resetRaw < QIQINeverSentinel) {
        double resetMs = resetRaw < 1e11 ? resetRaw * 1000.0 : resetRaw;  // <1e11 判为秒级
        NSDate *cand = [NSDate dateWithTimeIntervalSince1970:resetMs / 1000.0];
        if (cand.timeIntervalSinceNow > 0) planReset = cand;
    }

    NSDate *nearest = nil;
    NSInteger activeCount = 0, soonCount = 0;
    double soonCredits = 0;
    for (id raw in detail) {
        NSDictionary *x = QIDict(raw);
        if (!x || !QIBoolValue(x[@"is_active"])) continue;
        double ms = QIDouble(x[@"expires_at"]);
        if (ms <= 0 || ms >= QIQINeverSentinel) continue;
        NSDate *d = [NSDate dateWithTimeIntervalSince1970:ms / 1000.0];
        NSTimeInterval left = [d timeIntervalSinceNow];
        if (left <= 0) continue;   // v1.8.10：已过期包不计入活跃包数
        activeCount++;
        if (!nearest || [d compare:nearest] == NSOrderedAscending) nearest = d;
        if (left <= 7 * 86400) {
            soonCount++;
            soonCredits += QIDouble(x[@"remaining_value"]);
        }
    }
    return @{ @"ok": @YES,
              @"used": @(tUsed), @"total": @(tTotal), @"remaining": @(tRem),
              @"percentage": @(QIDouble(totalSum[@"usage_percentage"])),
              @"totalRemaining": @(tRem), @"totalLimit": @(tTotal),
              @"planRemaining": @(planRem),
              @"planTotal": @(planTotal),
              @"resourceRemaining": @(rpRem + dedRem),   // 资源包口径含专用包，与 total 闭合
              @"dedicatedRemaining": @(dedRem),
              @"packageCount": @(activeCount),
              @"planResetAt": planReset ?: [NSNull null],
              @"nearestExpiry": nearest ?: [NSNull null],
              @"soonCount": @(soonCount), @"soonCredits": @(soonCredits),
              @"detail": detail };
}

@end
