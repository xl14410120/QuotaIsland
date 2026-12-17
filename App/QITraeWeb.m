#import "QITraeWeb.h"
#import "QICommon.h"   // v1.7.2：JSON 类型安全取值
#import <CommonCrypto/CommonCrypto.h>
#import <Security/Security.h>
#import <sqlite3.h>

static NSString *const QITraeUsageURL = @"https://api.trae.cn/trae/api/v2/pay/ide_user_ent_usage";

/// 与 QIQoderWeb 共用同一份「Chrome Safe Storage」主密钥（0600）。
/// Qoder 通道在 v1.5.6 已引导用户授权过一次，TRAE 接入时无需再次弹授权框。
static NSString *QITraeKeyPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/QuotaIsland/chrome-storage-key"];
}
static NSString *QIChromeCookiePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/Google/Chrome/Default/Cookies"];
}
static NSError *QITWError(NSString *msg) {
    return [NSError errorWithDomain:@"QITraeWeb" code:1
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

/// 2026-11-18：IDE 扩展（trae-token-bridge）导出的自动续期 token。
/// 格式见文档 §7.2：{"token":<Cloud-IDE-JWT>,"userId":..,"expiredAt":<ms或s>}
/// 先于 Cookie 使用——浏览器会话可能是另一个账号（只有 500 分），
/// IDE token 才对应 IDE 里那个 2600 分的账号。每次现读，不缓存、不落盘。
static NSString *QITWIdeToken(void) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@".trae-cn/trae-token.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return nil;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![d isKindOfClass:NSDictionary.class]) return nil;
    NSString *token = QIStr(d[@"token"]);
    if (!token.length) return nil;
    // 过期校验：提前 60 秒视为已过期，避免用将失效的 token 撞 401。
    NSNumber *exp = QINumber(d[@"expiredAt"]);
    if (exp) {
        double e = exp.doubleValue;
        NSTimeInterval secs = (e > 1e12) ? e / 1000.0 : e;   // 兼容 ms / s
        if (secs > 0 && [[NSDate date] timeIntervalSince1970] > secs - 60.0) return nil;
    }
    return token;
}

/// 文档 §4.1：网关只认这几个 Cookie；多余的同域 Cookie 不发送，减少体积也避免噪声。
static NSSet<NSString *> *QITraeCookieNames(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithObjects:@"sessionid", @"sessionid_ss", @"sid_tt",
             @"uid_tt", @"uid_tt_ss", @"passport_auth_status",
             @"passport_csrf_token", nil];
    });
    return s;
}

#pragma mark - Cookie 解密（与 QIQoderWeb 同一套 Chrome v10 算法）

/// Chrome macOS v10：key = PBKDF2-HMAC-SHA1(password, "saltysalt", 1003, 16B)，
/// IV = 16 个空格，AES-128-CBC + PKCS7。新版 Chromium 明文前 32 字节是
/// sha256(host_key) 域绑定前缀，需剥离（按"前段二进制、后段可打印"判定）。
static NSString *QITWDecrypt(NSData *blob, NSData *masterKey) {
    if (blob.length < 19 || memcmp(blob.bytes, "v10", 3) != 0) return nil;
    const uint8_t *ct = (const uint8_t *)blob.bytes + 3;
    size_t ctLen = blob.length - 3;
    if (ctLen % 16 != 0) return nil;

    uint8_t key[16];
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
        if (headBinary && tailPrintable)
            out = [NSMutableData dataWithBytes:p + 32 length:moved - 32];
    }
    NSString *s = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding];
    return s.length ? s : nil;
}

/// 只读打开 Chrome Cookies（WAL 可见优先，失败回退 immutable），
/// 只取中国站三域，返回拼好的 Cookie header。
/// 2026-11-18 复盘：绝不能用 LIKE '%trae%' —— .trae.ai 国际站也有同名
/// sessionid / sid_tt / uid_tt，混进来会让服务端拿到国际站会话直接 401/1001。
static NSString *QITWCookieHeader(NSError **error, NSDate **cookieExpiry) {
    NSData *master = [NSData dataWithContentsOfFile:QITraeKeyPath()];
    if (!master.length) {
        if (error) *error = QITWError(@"未授权 Chrome 会话 · 需显式授权一次");
        return nil;
    }
    NSString *dbPath = QIChromeCookiePath();
    if (![NSFileManager.defaultManager fileExistsAtPath:dbPath]) {
        if (error) *error = QITWError(@"未找到 Chrome 默认配置 Cookies");
        return nil;
    }
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(dbPath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc != SQLITE_OK && db) { sqlite3_close(db); db = NULL; }
    if (!db) {
        NSString *uri = [NSString stringWithFormat:@"file:%@?immutable=1",
                         [dbPath stringByReplacingOccurrencesOfString:@" " withString:@"%20"]];
        rc = sqlite3_open_v2(uri.UTF8String, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, NULL);
    }
    if (rc != SQLITE_OK || !db) {
        if (error) *error = QITWError(@"无法只读打开 Chrome Cookies");
        if (db) sqlite3_close(db);
        return nil;
    }

    // 严格限定中国站三域；按 creation_utc 升序，同名 Cookie 后面覆盖前面，
    // 保证拿到的是最新创建（= 最近一次登录轮换后）的会话，而不是旧值。
    const char *sql =
        "SELECT host_key, name, encrypted_value, value, expires_utc, creation_utc FROM cookies "
        "WHERE host_key IN ('.trae.cn', 'www.trae.cn', 'api.trae.cn') "
        "ORDER BY creation_utc ASC";
    sqlite3_stmt *st = NULL;
    NSMutableDictionary<NSString *, NSString *> *jar = [NSMutableDictionary dictionary];
    NSSet<NSString *> *keep = QITraeCookieNames();
    if (sqlite3_prepare_v2(db, sql, -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            const unsigned char *n = sqlite3_column_text(st, 1);
            if (!n) continue;
            NSString *name = [NSString stringWithUTF8String:(const char *)n];
            if (![keep containsObject:name]) continue;
            const unsigned char *h = sqlite3_column_text(st, 0);
            NSString *host = h ? [NSString stringWithUTF8String:(const char *)h] : @"?";
            NSData *blob = [NSData dataWithBytes:sqlite3_column_blob(st, 2)
                                          length:(NSUInteger)sqlite3_column_bytes(st, 2)];
            NSString *v = QITWDecrypt(blob, master);
            if (!v.length) {
                const unsigned char *plain = sqlite3_column_text(st, 3);
                if (plain) v = [NSString stringWithUTF8String:(const char *)plain];
            }
            if (!v.length) continue;
            jar[name] = v;   // creation_utc 升序 → 同名后来者覆盖，取最新会话
            // 脱敏诊断：只记域名 + Cookie 名 + 值前 6 位，绝不打印完整凭证。
            if (getenv("QI_TRAE_COOKIE_DEBUG")) {
                NSString *head = v.length >= 6 ? [v substringToIndex:6] : v;
                fprintf(stderr, "[trae-cookie] host=%s name=%s head=%s\n",
                        host.UTF8String ?: "", name.UTF8String ?: "", head.UTF8String ?: "");
            }
            if ([name isEqualToString:@"sessionid"] && cookieExpiry) {
                sqlite3_int64 exp = sqlite3_column_int64(st, 4);
                if (exp > 0) {
                    NSTimeInterval t = (double)exp / 1000000.0 - 11644473600.0;
                    *cookieExpiry = [NSDate dateWithTimeIntervalSince1970:t];
                }
            }
        }
        sqlite3_finalize(st);
    }
    sqlite3_close(db);

    if (!jar[@"sessionid"]) {
        if (error) *error = QITWError(@"未找到浏览器会话 · 请在 Chrome 登录 www.trae.cn");
        return nil;
    }
    // 稳定顺序，便于排查（不打印值）。
    NSArray<NSString *> *order = @[@"sessionid", @"sessionid_ss", @"sid_tt", @"uid_tt",
                                   @"uid_tt_ss", @"passport_auth_status", @"passport_csrf_token"];
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *k in order) if (jar[k]) [parts addObject:[NSString stringWithFormat:@"%@=%@", k, jar[k]]];
    return [parts componentsJoinedByString:@"; "];
}

#pragma mark - 取数

/// 用单个凭据发一次请求。成功返回解析后的 JSON；失败返回 nil 并填充 error，
/// 鉴权失败用 code=401/403 标记（供上层决定是否降级到下一个凭据）。
static NSDictionary *_Nullable QITWRequest(NSString *kind, NSString *credential,
                                           NSError **error) {
    NSURL *url = [NSURL URLWithString:QITraeUsageURL];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:12];
    req.HTTPMethod = @"POST";
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"require_usage": @YES,
                                                             @"req_source": @1}
                                                   options:0 error:NULL];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json, text/plain, */*" forHTTPHeaderField:@"Accept"];
    if ([kind isEqualToString:@"ide"]) {
        // 文档 §7.2：IDE 扩展导出的是裸 token，网关要 Cloud-IDE-JWT 前缀。
        [req setValue:[@"Cloud-IDE-JWT " stringByAppendingString:credential]
   forHTTPHeaderField:@"Authorization"];
    } else {
        [req setValue:credential forHTTPHeaderField:@"Cookie"];
    }
    [req setValue:@"https://www.trae.cn/" forHTTPHeaderField:@"Referer"];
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
    // v1.7.2：超时后回调块可能仍在写槽位，按 wait 返回值分叉，超时不再读。
    long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)));
    [session invalidateAndCancel];
    if (waited != 0) {
        if (error) *error = QITWError(@"接口请求超时（15 秒无响应）");
        return nil;
    }
    if (netErr) {
        if (error) *error = QITWError([NSString stringWithFormat:@"接口请求失败：%@",
                                       netErr.localizedDescription]);
        return nil;
    }
    if (status == 401 || status == 403) {
        if (error) *error = [NSError errorWithDomain:@"QITraeWeb" code:status
                          userInfo:@{NSLocalizedDescriptionKey:
                            [NSString stringWithFormat:@"%@ 会话鉴权失败（HTTP %ld）",
                             [kind isEqualToString:@"ide"] ? @"IDE" : @"网页", (long)status]}];
        return nil;
    }
    if (status != 200 || !body.length) {
        if (error) *error = QITWError([NSString stringWithFormat:@"接口返回 HTTP %ld", (long)status]);
        return nil;
    }
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    if (![j isKindOfClass:NSDictionary.class]) {
        if (error) *error = QITWError(@"接口返回无法解析");
        return nil;
    }
    return j;
}

@implementation QITraeWeb

+ (NSDictionary *)fetchCredits:(NSError **)error {
    // 凭据优先级（文档 §7.3）：IDE token（自动续期，对应 IDE 账号）→
    // Chrome 中国站 Cookie（可能是另一个账号，仅作兜底）。每次现取现用，不缓存。
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    NSString *ideToken = QITWIdeToken();
    if (ideToken.length)
        [candidates addObject:@{@"kind": @"ide", @"value": ideToken}];
    NSDate *cookieExpiry = nil;
    NSError *cookieErr = nil;
    NSString *cookie = QITWCookieHeader(&cookieErr, &cookieExpiry);
    if (cookie.length)
        [candidates addObject:@{@"kind": @"cookie", @"value": cookie}];
    if (!candidates.count) {
        if (error) *error = cookieErr ?: QITWError(@"未找到 TRAE 凭据 · 请登录 IDE 或 www.trae.cn");
        return nil;
    }

    // 逐个凭据尝试；只有 401/403 才降级，网络/解析错误直接返回。
    NSDictionary *j = nil;
    NSString *usedKind = nil;
    BOOL sawAuthFailure = NO;
    for (NSDictionary *cred in candidates) {
        NSString *kind = cred[@"kind"];
        NSError *err = nil;
        NSDictionary *r = QITWRequest(kind, cred[@"value"], &err);
        if (r) { j = r; usedKind = kind; break; }
        if (err.code == 401 || err.code == 403) { sawAuthFailure = YES; continue; }
        if (error) *error = err;
        return nil;
    }
    if (!j) {
        if (error) *error = sawAuthFailure
            ? QITWError(@"TRAE 会话已失效 · 请重新登录 IDE 或 www.trae.cn")
            : QITWError(@"未取到 TRAE 积分");
        return nil;
    }
    // v1.9.1：纯解析钩子。指向一个 JSON 文件时只读该文件走同一段解析逻辑，
    // 不联网、不碰 Cookie，供 traeedge 探针覆盖归零/字段缺失/负值边界。
    NSString *fixture = NSProcessInfo.processInfo.environment[@"QI_TRAE_FIXTURE"];
    if (fixture.length) {
        NSData *fd = [NSData dataWithContentsOfFile:fixture];
        NSDictionary *fj = [NSJSONSerialization JSONObjectWithData:fd options:0 error:NULL];
        if (![fj isKindOfClass:NSDictionary.class]) {
            if (error) *error = QITWError(@"fixture 无法解析");
            return nil;
        }
        j = fj;
        cookieExpiry = nil; usedKind = @"fixture";
    }
    NSDictionary *sum = j[@"usage_summary"];
    NSArray *packs = j[@"user_entitlement_pack_list"];
    // 脱敏诊断：只打印聚合字段的类型与数值，不输出 Cookie / token / 账号信息。
    if (getenv("QI_DUMP_TRAE")) {
        id ta = sum[@"total_amount"], ca = sum[@"consumed_amount"], tb = j[@"total_balance"];
        printf("[trae raw] usage_summary=%s total_amount=%s(%s) consumed_amount=%s(%s) total_balance=%s(%s) ratio=%s packs=%lu\n",
               [sum isKindOfClass:NSDictionary.class] ? "DICT" : "NON-DICT",
               [[ta class] description].UTF8String ?: "-", [[ta description] UTF8String] ?: "-",
               [[ca class] description].UTF8String ?: "-", [[ca description] UTF8String] ?: "-",
               [[tb class] description].UTF8String ?: "-", [[tb description] UTF8String] ?: "-",
               [[sum[@"consumption_ratio"] description] UTF8String] ?: "-",
               (unsigned long)([packs isKindOfClass:NSArray.class] ? packs.count : 0));
        printf("[trae raw] usage_summary_keys=%s\n",
               [[[sum allKeys] sortedArrayUsingSelector:@selector(compare:)] description].UTF8String ?: "-");
        fflush(stdout);
    }
    if (![sum isKindOfClass:NSDictionary.class] || ![packs isKindOfClass:NSArray.class]) {
        if (error) *error = QITWError(@"接口返回缺少积分字段");
        return nil;
    }
    // v1.7.2：先确认聚合字段真实存在，避免字段改名 / null 时把缺失当 0 写进维度。
    // v1.9.1：官网余额耗尽后顶层 total_balance 会整个消失（实测 total=3400 /
    // consumed=3400 / ratio=1 时该键不存在）。此时用 total-consumed 推导余额，
    // 不是把缺失当 0 —— 推导值由两个真实字段交叉验证，且必须满足闭合与非负。
    // 只有 total_balance 缺失（nil / NSNull）才走推导；字段存在但类型非法仍拒绝。
    id balanceRaw = j[@"total_balance"];
    BOOL balanceMissing = (balanceRaw == nil || [balanceRaw isKindOfClass:NSNull.class]);
    if (!QIHasNumber(sum[@"total_amount"]) || !QIHasNumber(sum[@"consumed_amount"]) ||
        (!balanceMissing && !QIHasNumber(balanceRaw))) {
        if (error) *error = QITWError(@"接口积分字段缺失 · 拒绝写入");
        return nil;
    }
    double total = QIDouble(sum[@"total_amount"]);
    double consumed = QIDouble(sum[@"consumed_amount"]);
    // 推导值必须非负；consumed > total 属异常，拒绝而不是显示负余额。
    if (balanceMissing && consumed > total) {
        if (error) *error = QITWError(@"已用大于发放 · 拒绝写入");
        return nil;
    }
    double remaining = balanceMissing ? (total - consumed) : QIDouble(balanceRaw);
    double ratio = QIDouble(sum[@"consumption_ratio"]) * 100.0;
    // 文档 §2.2：服务端聚合值与逐包相加可能有 0.0x 浮点差，故只校验聚合三项自身闭合，
    // 容差放宽到 0.5，不拿逐包之和去反推总额。
    if (total <= 0 || consumed < 0 || remaining < 0 ||
        fabs(total - consumed - remaining) > 0.5) {
        if (error) *error = QITWError(@"接口数值不闭合 · 拒绝写入");
        return nil;
    }

    NSDate *nearest = nil;
    NSString *nearestName = nil;
    // v1.6.8：product_type=0 的权益项不是积分包，但它的 display_desc 正是会员档位名
    // （实测为「免费」）。单独提取给看板第 3 行，避免编造套餐信息。
    NSString *membership = nil;
    NSInteger packCount = 0, soonCount = 0;
    double soonCredits = 0;
    NSMutableArray<NSDictionary *> *detail = [NSMutableArray array];
    for (NSDictionary *p in packs) {
        if (![p isKindOfClass:NSDictionary.class] || QIBoolValue(p[@"is_hide"])) continue;
        NSDictionary *base = p[@"entitlement_base_info"];
        NSDictionary *quota = base[@"quota"];
        id limitRaw = quota[@"credits_limit"];
        // product_type=0 的会员权益没有 credits_limit，是权益不是积分包，不参与额度聚合；
        // 但它的 display_desc 是真实档位名，取出来供「会员档位」行使用。
        if (!limitRaw) {
            NSInteger ptype = QIInteger(base[@"product_type"]);
            NSString *desc = [p[@"display_desc"] isKindOfClass:NSString.class] ? p[@"display_desc"] : nil;
            if (!membership.length && ptype == 0 && desc.length) membership = desc;
            continue;
        }
        double limit = QIDouble(limitRaw);
        if (limit <= 0) continue;
        double used = QIDouble(QIDict(p[@"usage"])[@"credits_amount"]);
        used = MAX(0, MIN(limit, used));
        double remain = MAX(0, limit - used);
        packCount++;

        double exp = QIDouble(p[@"expire_time"]);
        if (exp <= 0) exp = QIDouble(base[@"end_time"]);
        NSDate *d = exp > 0 ? [NSDate dateWithTimeIntervalSince1970:exp] : nil;
        NSTimeInterval left = d ? [d timeIntervalSinceNow] : 0;
        if (d && left > 0) {
            if (!nearest || [d compare:nearest] == NSOrderedAscending) {
                nearest = d;
                nearestName = p[@"display_desc"] ?: @"积分包";
            }
            if (left <= 30 * 86400) { soonCount++; soonCredits += remain; }
        }
        [detail addObject:@{ @"name": p[@"display_desc"] ?: @"积分包",
                             @"group": p[@"group_name"] ?: @"",
                             @"limit": @(limit), @"used": @(used), @"remain": @(remain),
                             @"expire_at": d ?: [NSNull null] }];
    }
    [detail sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        id ea = a[@"expire_at"], eb = b[@"expire_at"];
        if (![ea isKindOfClass:NSDate.class]) return NSOrderedDescending;
        if (![eb isKindOfClass:NSDate.class]) return NSOrderedAscending;
        return [ea compare:eb];
    }];

    // 2026-11-18：账号结构诊断。IDE 账号（预期）有 2600 总额 / 3 个包；
    // 浏览器若登了另一个账号，只有 500 的「每月登录赠送」。不拒绝显示，
    // 但把信号带出去，让看板注明当前是哪个账号，避免静默显示错账号数据。
    BOOL freshman = QIBoolValue(j[@"is_pay_freshman"]);
    BOOL lookLikeWrongAccount = (freshman && total <= 500.0 && packCount <= 1);

    return @{ @"ok": @YES,
              @"total": @(total), @"remaining": @(remaining), @"consumed": @(consumed),
              @"ratio": @(ratio), @"packCount": @(packCount),
              @"balanceDerived": @(balanceMissing),
              @"nearestExpiry": nearest ?: [NSNull null],
              @"nearestName": nearestName ?: @"",
              @"membership": membership ?: @"",
              @"soonCount": @(soonCount), @"soonCredits": @(soonCredits),
              @"cookieExpires": cookieExpiry ?: [NSNull null],
              @"credentialSource": usedKind ?: @"unknown",
              @"wrongAccountSuspect": @(lookLikeWrongAccount),
              @"detail": detail };
}

+ (NSString *)sessionStatusText {
    NSString *path = QITraeKeyPath();
    if (![NSFileManager.defaultManager fileExistsAtPath:path])
        return @"未授权 · 与 Qoder 共用 Chrome 会话主密钥";
    NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    NSNumber *mode = a[NSFilePosixPermissions];
    BOOL safe = mode && ([mode unsignedShortValue] & 0077) == 0;
    return [NSString stringWithFormat:@"已授权 · Chrome 主密钥 %@（Qoder / TRAE 共用）",
            safe ? @"0600" : @"权限异常"];
}

@end
