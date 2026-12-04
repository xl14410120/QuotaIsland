#import "QIMiniMaxWeb.h"
#import "QICommon.h"
#import <CommonCrypto/CommonDigest.h>

/// 签名盐本机私有，不入库。读取顺序：环境变量 QI_MINIMAX_SIGN_SALT（自检/CI）→
/// private-config.json 的 minimaxSignSalt。缺失时返回 nil，调用方拒绝签名。
static NSString * _Nullable QIMWSignSalt(void) {
    const char *env = getenv("QI_MINIMAX_SIGN_SALT");
    if (env && env[0]) return @(env);
    return QIPrivateConfig(@"minimaxSignSalt");
}

static NSError *QIMWError(NSString *msg) {
    return [NSError errorWithDomain:@"QIMiniMaxWeb" code:1
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

#pragma mark - 工具：MD5 / URL 编码（与 JS encodeURIComponent 对齐）

static NSString *QIMWMD5(NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5(d.bytes, (CC_LONG)d.length, digest);
#pragma clang diagnostic pop
    NSMutableString *out = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) [out appendFormat:@"%02x", digest[i]];
    return out;
}

/// 与 Python urllib.parse.quote / JS encodeURIComponent 对齐的百分号编码。
/// 默认保留 A-Za-z0-9-_.!~*'()（encodeURIComponent 的 unreserved 集），
/// extraSafe 额外保留的字符（签名串场景传 "~()*!.'-"）。
static NSString *QIMWEncode(NSString *s, NSString *extraSafe) {
    const unsigned char *bytes = (const unsigned char *)s.UTF8String;
    NSUInteger len = strlen((const char *)bytes);
    NSMutableString *out = [NSMutableString stringWithCapacity:len];
    for (NSUInteger i = 0; i < len; i++) {
        unsigned char c = bytes[i];
        BOOL keep = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                    (c >= '0' && c <= '9') ||
                    strchr("-_.!~*'()", c) != NULL ||
                    (extraSafe.length && strchr(extraSafe.UTF8String, c) != NULL);
        if (keep) [out appendFormat:@"%c", c];
        else [out appendFormat:@"%%%02X", c];
    }
    return out;
}

#pragma mark - 凭据（现取现用；v1.8.11 支持 OAuth refresh_token 自动续期）

/// OAuth 端点来自 MiniMax Code 客户端 @mavis/oauth-core/dist/endpoint-config.js：
///   cn → https://account.minimax.cn/oauth2/token
///   en → https://account.minimax.io/oauth2/token
/// 表单参数来自 oauth-client.js refreshToken()：grant_type=refresh_token、
/// client_id=mcode-public、scope=agent.default、audience=agent-backend。
/// 这是标准 OAuth 令牌刷新，不是业务写接口；access/refresh 双轮转后写回本机凭据文件，
/// 让看板不再依赖用户每天手动登录。成功 tokens 只落 0600 文件，绝不打印、不缓存。
static NSString *const QIMWOAuthClientId = @"mcode-public";
static NSString *const QIMWOAuthScope = @"agent.default";
static NSString *const QIMWOAuthAudience = @"agent-backend";

static NSString *QIMWAccountOrigin(NSString *region) {
    return [region isEqualToString:@"en"] ? @"https://account.minimax.io"
                                           : @"https://account.minimax.cn";
}

static NSString *QIMWAgentHost(NSString *region) {
    return [region isEqualToString:@"en"] ? @"https://agent.minimax.io"
                                           : @"https://agent.minimax.cn";
}

static BOOL QIMWWriteJSON(NSString *path, NSDictionary *obj, NSError **error) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:error];
    if (!data) return NO;
    if (![data writeToFile:path options:NSDataWritingAtomic error:error]) return NO;
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @(0600)}
                                   ofItemAtPath:path error:NULL];
    return YES;
}

/// 不联网、不校验有效期，只读当前 auth.json 的原始记录。
static NSDictionary *_Nullable QIMWLoadCredential(NSString *region, NSString *authPath,
                                                  NSError **error) {
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:authPath]
                                                         options:0 error:NULL];
    NSDictionary *records = QIDict(root[@"records"]);
    NSDictionary *rec = nil; NSString *key = nil;
    for (NSString *k in records) {
        NSDictionary *v = QIDict(records[k]);
        if (![v isKindOfClass:NSDictionary.class]) continue;
        if (!rec || [QIStr(v[@"clientId"]) isEqualToString:QIMWOAuthClientId]) { rec = v; key = k; }
        if ([QIStr(v[@"clientId"]) isEqualToString:QIMWOAuthClientId] &&
            QIStr(v[@"accessToken"]).length) { rec = v; key = k; break; }
    }
    NSString *token = QIStr(rec[@"accessToken"]);
    if (!token.length) {
        if (error) *error = QIMWError(@"未找到 MiniMax 登录凭据 · 请在 MiniMax Code 客户端登录");
        return nil;
    }
    return @{ @"token": token,
              @"refreshToken": QIStr(rec[@"refreshToken"]) ?: @"",
              @"expMs": @(QIDouble(rec[@"expiresAtMs"])),
              @"generation": @(QIInteger(rec[@"generation"])),
              @"region": region,
              @"authPath": authPath,
              @"recordKey": key ?: @"",
              @"root": root ?: @{} };
}

/// 解析 /oauth2/token 响应；逐字段校验，拒绝半截响应写回凭据文件。
static NSDictionary *_Nullable QIMWParseGrant(NSData *data, NSError **error) {
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![j isKindOfClass:NSDictionary.class]) {
        if (error) *error = QIMWError(@"MiniMax 续期响应无法解析");
        return nil;
    }
    NSString *err = QIStr(j[@"error"]);
    if (err.length) {
        if (error) *error = QIMWError([NSString stringWithFormat:@"MiniMax 续期被拒 · %@", err]);
        return nil;
    }
    NSString *at = QIStr(j[@"access_token"]);
    NSString *rt = QIStr(j[@"refresh_token"]);
    NSString *tt = QIStr(j[@"token_type"]);
    double expiresIn = QIDouble(j[@"expires_in"]);
    NSString *scope = QIStr(j[@"scope"]);
    BOOL scopeOK = [[scope componentsSeparatedByString:@" "] containsObject:QIMWOAuthScope];
    if (!at.length || !rt.length || ![[tt lowercaseString] isEqualToString:@"bearer"] ||
        expiresIn <= 0 || !scopeOK) {
        if (error) *error = QIMWError(@"MiniMax 续期响应字段缺失 · 拒绝写入");
        return nil;
    }
    return @{ @"accessToken": at, @"refreshToken": rt, @"expiresIn": @(expiresIn),
              @"scope": scope, @"tokenType": @"Bearer" };
}

/// 用 refresh_token 续期并把新令牌写回 auth.json / auth-state.json。
/// @synchronized 防止同一进程并发刷新；网络前后比对 mtime，若客户端期间已写盘则直接复用客户端结果。
static NSDictionary *_Nullable QIMWRefresh(NSDictionary *cred, NSError **error) {
    @synchronized (QIMiniMaxWeb.class) {
        NSString *region = cred[@"region"];
        NSString *authPath = cred[@"authPath"];
        NSString *statePath = [[authPath stringByDeletingLastPathComponent]
                               stringByAppendingPathComponent:@"auth-state.json"];
        NSDictionary *current = QIMWLoadCredential(region, authPath, error);
        if (!current) return nil;
        NSString *rt = current[@"refreshToken"];
        if (!rt.length) {
            if (error) *error = QIMWError(@"MiniMax 续期令牌缺失 · 打开 MiniMax Code 登录");
            return nil;
        }
        NSDate *mtimeBefore = [NSFileManager.defaultManager attributesOfItemAtPath:authPath
                                                                            error:NULL][NSFileModificationDate];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
            [NSURL URLWithString:[NSString stringWithFormat:@"%@/oauth2/token",
                                  QIMWAccountOrigin(region)]]
            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12];
        req.HTTPMethod = @"POST";
        [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
        [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = [[NSString stringWithFormat:
            @"grant_type=refresh_token&refresh_token=%@&client_id=%@&scope=%@&audience=%@",
            QIMWEncode(rt, @"-_.~"), QIMWEncode(QIMWOAuthClientId, @"-_.~"),
            QIMWEncode(QIMWOAuthScope, @"-_.~"), QIMWEncode(QIMWOAuthAudience, @"-_.~")]
            dataUsingEncoding:NSUTF8StringEncoding];

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.URLCache = nil;
        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData *body = nil; __block NSInteger code = 0; __block NSError *netErr = nil;
        [[session dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            body = d; netErr = e;
            code = [r isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)r statusCode] : 0;
            dispatch_semaphore_signal(sem);
        }] resume];
        long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)));
        [session invalidateAndCancel];
        if (waited != 0) { if (error) *error = QIMWError(@"MiniMax 续期超时（15 秒无响应）"); return nil; }
        if (netErr) { if (error) *error = QIMWError([NSString stringWithFormat:@"MiniMax 续期失败：%@", netErr.localizedDescription]); return nil; }
        if (code != 200 || !body.length) {
            if (error) *error = QIMWError([NSString stringWithFormat:@"MiniMax 续期 HTTP %ld", (long)code]);
            return nil;
        }
        NSDictionary *grant = QIMWParseGrant(body, error);
        if (!grant) return nil;

        NSDate *mtimeAfter = [NSFileManager.defaultManager attributesOfItemAtPath:authPath
                                                                           error:NULL][NSFileModificationDate];
        if (mtimeBefore && mtimeAfter && [mtimeAfter timeIntervalSinceDate:mtimeBefore] > 0.001) {
            // 客户端在请求期间续期过：不覆盖，复用它的新令牌。
            return QIMWLoadCredential(region, authPath, error);
        }
        NSMutableDictionary *root = [QIDict(current[@"root"]) mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *records = [QIDict(root[@"records"]) mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *rec = [QIDict(records[current[@"recordKey"]]) mutableCopy] ?: [NSMutableDictionary dictionary];
        long long nowMs = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
        rec[@"accessToken"] = grant[@"accessToken"];
        rec[@"refreshToken"] = grant[@"refreshToken"];
        rec[@"expiresAtMs"] = @(nowMs + (long long)(QIDouble(grant[@"expiresIn"]) * 1000.0));
        rec[@"generation"] = @(QIInteger(current[@"generation"]) + 1);
        rec[@"tokenType"] = @"Bearer";
        rec[@"clientId"] = QIMWOAuthClientId;
        rec[@"audience"] = QIMWOAuthAudience;
        rec[@"scopes"] = @[QIMWOAuthScope];
        records[current[@"recordKey"]] = rec;
        root[@"records"] = records;
        if (!QIMWWriteJSON(authPath, root, error)) return nil;

        NSMutableDictionary *state = [[NSJSONSerialization JSONObjectWithData:
            [NSData dataWithContentsOfFile:statePath] options:0 error:NULL] mutableCopy];
        if ([state isKindOfClass:NSDictionary.class]) {
            state[@"status"] = @"authenticated";
            state[@"generation"] = rec[@"generation"];
            state[@"expiresAtMs"] = rec[@"expiresAtMs"];
            (void)QIMWWriteJSON(statePath, state, NULL);
        }
        NSMutableDictionary *out = [current mutableCopy];
        out[@"token"] = grant[@"accessToken"];
        out[@"refreshToken"] = grant[@"refreshToken"];
        out[@"expMs"] = rec[@"expiresAtMs"];
        out[@"generation"] = rec[@"generation"];
        out[@"refreshed"] = @YES;
        return out;
    }
}

/// 每次现读；令牌过期（含 60 秒时钟余量）时自动走 refresh_token 续期。
/// allowRefresh=NO 用于设置窗状态显示，绝不触发网络。
static NSDictionary *_Nullable QIMWCredential(BOOL allowRefresh, NSError **error) {
    NSString *home = NSHomeDirectory();
    NSString *base = [home stringByAppendingPathComponent:@".minimax/auth/prod"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *region = @"cn";
    NSArray *regions = [fm contentsOfDirectoryAtPath:base error:NULL] ?: @[];
    for (NSString *r in regions) {
        NSString *state = [[[base stringByAppendingPathComponent:r]
                            stringByAppendingPathComponent:@"mcode-public"]
                            stringByAppendingPathComponent:@"auth-state.json"];
        NSDictionary *sd = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:state]
                                                           options:0 error:NULL];
        if ([sd isKindOfClass:NSDictionary.class] && QIStr(sd[@"region"]).length) {
            region = QIStr(sd[@"region"]);
            break;
        }
    }
    NSString *authPath = [[[base stringByAppendingPathComponent:region]
                           stringByAppendingPathComponent:@"mcode-public"]
                           stringByAppendingPathComponent:@"auth.json"];
    NSDictionary *cred = QIMWLoadCredential(region, authPath, error);
    if (!cred) return nil;

    double nowMs = [[NSDate date] timeIntervalSince1970] * 1000.0;
    double expMs = QIDouble(cred[@"expMs"]);
    BOOL forceExpire = getenv("QI_TEST_MM_FORCE_EXPIRE") &&
                       strcmp(getenv("QI_TEST_MM_FORCE_EXPIRE"), "1") == 0;
    BOOL expired = forceExpire || expMs <= 0 || expMs - nowMs < 60000.0;
    if (expired) {
        if (!allowRefresh) {
            if (error) *error = QIMWError(@"MiniMax 本机令牌已到期 · 刷新看板可自动续期");
            return nil;
        }
        cred = QIMWRefresh(cred, error);
        if (!cred) {
            NSString *why = (error && *error) ? (*error).localizedDescription : @"续期失败";
            if (error) *error = QIMWError([NSString stringWithFormat:@"%@ · 打开 MiniMax Code 登录", why]);
            return nil;
        }
    }
    NSMutableDictionary *out = [cred mutableCopy];
    out[@"host"] = QIMWAgentHost(region);
    return out;
}

#pragma mark - 签名（纯函数，供探针断言）

static NSDictionary *QIMWSignHeaders(NSString *path, NSString *qs, NSString *body, long long now) {
    NSString *bodyStr = body.length ? body : @"";
    long long sec = now / 1000;
    NSString *signedTarget = QIMWEncode([NSString stringWithFormat:@"%@?%@", path, qs], @"~()*!.'-");
    NSString *yyRaw = [NSString stringWithFormat:@"%@_%@%@ooui",
                       signedTarget, bodyStr.length ? bodyStr : @"{}", QIMWMD5(@(now).stringValue)];
    NSString *sigRaw = [NSString stringWithFormat:@"%lld%@%@", sec, QIMWSignSalt() ?: @"", bodyStr];
    return @{ @"yy": QIMWMD5(yyRaw),
              @"x-timestamp": @(sec).stringValue,
              @"x-signature": QIMWMD5(sigRaw) };
}

#pragma mark - HTTP（签名 + 只读请求）

/// 发一个只读请求。extra 是业务查询参数（放在标准参数前）；body 为 nil 时是 GET。
static NSDictionary *_Nullable QIMWCall(NSDictionary *cred, NSString *path, NSString *method,
                                        NSDictionary *_Nullable payload, NSArray *extra,
                                        NSString *_Nullable uid, NSError **error) {
    long long now = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
    NSString *userId = uid.length ? uid : @"0";
    NSArray *stdParams = @[
        @{@"k":@"device_platform",@"v":@"web"}, @{@"k":@"biz_id",@"v":@"3"},
        @{@"k":@"app_id",@"v":@"3001"}, @{@"k":@"version_code",@"v":@"22201"},
        @{@"k":@"unix",@"v":@(now).stringValue},
        @{@"k":@"timezone_offset",@"v":@"28800"}, @{@"k":@"sys_language",@"v":@"zh"},
        @{@"k":@"lang",@"v":@"zh"}, @{@"k":@"device_id",@"v":@"0"},
        @{@"k":@"user_id",@"v":userId}, @{@"k":@"client",@"v":@"desktop"},
        @{@"k":@"region",@"v":cred[@"region"]}, @{@"k":@"is_desktop",@"v":@"1"},
    ];
    NSMutableArray *allParams = [NSMutableArray array];
    for (NSDictionary *e in extra) [allParams addObject:e];
    [allParams addObjectsFromArray:stdParams];
    NSMutableArray *pairs = [NSMutableArray arrayWithCapacity:allParams.count];
    for (NSDictionary *e in allParams) {
        [pairs addObject:[NSString stringWithFormat:@"%@=%@",
                          e[@"k"], QIMWEncode(QIStr(e[@"v"]) ?: @"", nil)]];
    }
    NSString *qs = [pairs componentsJoinedByString:@"&"];

    NSString *body = @"";
    if (payload) {
        NSData *bd = [NSJSONSerialization dataWithJSONObject:payload options:0 error:error];
        if (!bd) return nil;
        body = [[NSString alloc] initWithData:bd encoding:NSUTF8StringEncoding];
    }
    NSDictionary *sig = QIMWSignHeaders(path, qs, body, now);
    NSString *url = [NSString stringWithFormat:@"%@%@?%@", cred[@"host"], path, qs];

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12];
    req.HTTPMethod = method;
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", cred[@"token"]] forHTTPHeaderField:@"Authorization"];
    [req setValue:sig[@"yy"] forHTTPHeaderField:@"yy"];
    [req setValue:sig[@"x-timestamp"] forHTTPHeaderField:@"x-timestamp"];
    [req setValue:sig[@"x-signature"] forHTTPHeaderField:@"x-signature"];
    [req setValue:@"mcode-credits/1.0" forHTTPHeaderField:@"User-Agent"];
    if (payload) req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.URLCache = nil;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respBody = nil; __block NSInteger status = 0; __block NSError *netErr = nil;
    [[session dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        respBody = d; netErr = e;
        status = [r isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)r statusCode] : 0;
        dispatch_semaphore_signal(sem);
    }] resume];
    long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)));
    [session invalidateAndCancel];
    if (waited != 0) { if (error) *error = QIMWError(@"MiniMax 接口超时（15 秒无响应）"); return nil; }
    if (netErr) { if (error) *error = QIMWError([NSString stringWithFormat:@"MiniMax 接口失败：%@", netErr.localizedDescription]); return nil; }
    if (status != 200 || !respBody.length) { if (error) *error = QIMWError([NSString stringWithFormat:@"MiniMax 接口 HTTP %ld", (long)status]); return nil; }
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:respBody options:0 error:NULL];
    if (![j isKindOfClass:NSDictionary.class]) { if (error) *error = QIMWError(@"MiniMax 响应无法解析"); return nil; }
    // 业务错误藏在 HTTP 200 里：base_resp.status_code / statusInfo.code 非 0。
    NSInteger bizCode = QIInteger(QIDict(j[@"base_resp"])[@"status_code"]);
    if (bizCode != 0) {
        NSString *msg = QIStr(QIDict(j[@"base_resp"])[@"status_msg"]) ?: @"业务错误";
        if (error) *error = QIMWError([NSString stringWithFormat:@"MiniMax 业务错误 %ld · %@", (long)bizCode, msg]);
        return nil;
    }
    NSInteger statusInfoCode = QIInteger(QIDict(j[@"statusInfo"])[@"code"]);
    if (statusInfoCode != 0) {
        if (error) *error = QIMWError([NSString stringWithFormat:@"MiniMax 业务错误 %ld", (long)statusInfoCode]);
        return nil;
    }
    return j;
}

/// realUserID 进程内缓存（担保签名里的 user_id 参数一致）。
static NSString *QIMWRealUserID(NSDictionary *cred, NSError **error) {
    static NSString *cachedUid = nil;
    if (cachedUid.length) return cachedUid;
    NSDictionary *j = QIMWCall(cred, @"/v1/api/user/info", @"GET", nil, @[], @"0", error);
    NSDictionary *u = QIDict(QIDict(j[@"data"])[@"userInfo"]);
    NSString *uid = QIStr(u[@"realUserID"]) ?: QIStr(u[@"real_user_id"]);
    if (!uid.length) {
        if (error) *error = QIMWError(@"MiniMax 未取到 realUserID · 请检查客户端登录");
        return nil;
    }
    cachedUid = [uid copy];
    return cachedUid;
}

#pragma mark - 取数

@implementation QIMiniMaxWeb

+ (NSDictionary *)signHeadersForPath:(NSString *)path
                                  qs:(NSString *)qs
                                body:(NSString *)body
                                 now:(long long)now {
    return QIMWSignHeaders(path, qs, body, now);
}

+ (NSDictionary *)fetchCredits:(NSError **)error {
    NSDictionary *cred = QIMWCredential(YES, error);
    if (!cred) return nil;
    NSString *uid = QIMWRealUserID(cred, error);
    if (!uid) return nil;

    // ① 个人 workspace_id（失败不致命，实测个人 workspace 的 id = 0）。
    NSInteger workspaceId = 0;
    NSError *extraErr = nil;
    NSDictionary *extra = QIMWCall(cred, @"/matrix/api/v1/user/get_user_extra_info", @"POST", @{}, @[], uid, &extraErr);
    if (extra) {
        for (id raw in QIArray(extra[@"workspaces"]) ?: @[]) {
            NSDictionary *w = QIDict(raw);
            if (QIInteger(w[@"workspace_type"]) == 1) { workspaceId = QIInteger(w[@"id"]); break; }
        }
    }

    // ② 主数值：积分余额只看 op_credit_summary.total_remaining_amount。
    NSDictionary *mem = QIMWCall(cred, @"/matrix/api/v1/commerce/get_membership_info", @"POST",
                                 @{@"workspace_id": @(workspaceId)}, @[], uid, error);
    if (!mem) return nil;
    NSDictionary *sum = QIDict(mem[@"op_credit_summary"]);
    if (!QIHasNumber(sum[@"total_remaining_amount"])) {
        if (error) *error = QIMWError(@"MiniMax 积分字段缺失 · 拒绝写入");
        return nil;
    }
    double total = QIDouble(sum[@"total_remaining_amount"]);
    double purchased = QIDouble(sum[@"purchased_remaining_amount"]);
    double free = QIDouble(sum[@"free_remaining_amount"]);
    // purchased / free 可选缺失时按 0，但总余额必须闭合（容差 0.01）。
    if (fabs(total - purchased - free) > 0.01 || total < 0) {
        if (error) *error = QIMWError([NSString stringWithFormat:
            @"MiniMax 积分数值不闭合 · 拒绝写入（%.2f ≠ %.2f + %.2f）", total, purchased, free]);
        return nil;
    }

    // ③ 逐笔明细：只用来取到期日 / 30 天临期，不作为余额（两次采样间会消耗）。
    // v1.8.2：把逐笔也原样回传给看板构造悬浮明细，修「近期无失效 / 逐笔为空」。
    NSDate *nearest = nil;
    NSInteger soonCount = 0; double soonCredits = 0; NSInteger detailCount = 0;
    NSMutableArray<NSDictionary *> *details = [NSMutableArray array];
    NSError *detailErr = nil;
    NSDictionary *det = QIMWCall(cred, @"/minimax-cloud/api/v1/credit/details", @"GET", nil,
        @[@{@"k":@"page_number",@"v":@"1"},
          @{@"k":@"page_size",@"v":@"50"},
          @{@"k":@"include_expired",@"v":@"true"}], uid, &detailErr);
    if (det) {
        NSArray *rows = QIArray(det[@"details"]) ?: @[];
        detailCount = QIInteger(det[@"total_count"]);
        NSDate *now = [NSDate date];
        NSDate *limit = [now dateByAddingTimeInterval:30 * 86400];
        for (id raw in rows) {
            NSDictionary *r = QIDict(raw);
            double ms = QIDouble(r[@"expire_at_ms"]);
            if (ms <= 0) continue;
            NSDate *exp = [NSDate dateWithTimeIntervalSince1970:ms / 1000.0];
            double granted = QIDouble(r[@"granted_amount"]);
            double remain = QIDouble(r[@"remaining_amount"]);
            double consumed = QIDouble(r[@"consumed_amount"]);
            // 单笔闭合校验：granted - consumed == remain（容差 0.01），不闭合丢弃。
            if (fabs(granted - consumed - remain) > 0.01) continue;
            NSInteger type = QIInteger(r[@"credit_type"]);  // 1=购买 2=免费/签到
            double grantedMs = QIDouble(r[@"granted_at_ms"]);
            NSDate *grantedAt = grantedMs > 0
                ? [NSDate dateWithTimeIntervalSince1970:grantedMs / 1000.0] : nil;
            BOOL expired = [exp timeIntervalSinceNow] <= 0;
            [details addObject:@{@"date": exp,
                                 @"grantedAt": grantedAt ?: [NSNull null],
                                 @"remain": @(remain), @"capacity": @(granted),
                                 @"consumed": @(consumed), @"type": @(type),
                                 @"expired": @(expired)}];
            if (expired) continue;                            // 已过期不计入临期/最近
            if (remain <= 0) continue;                        // 已用尽不会造成损失
            if (!nearest || [exp compare:nearest] == NSOrderedAscending) nearest = exp;
            if ([exp compare:limit] != NSOrderedDescending) { soonCount++; soonCredits += remain; }
        }
    }

    // ④ 签到状态：可选维度，失败不致命。
    BOOL todaySigned = NO; double nextReward = 0;
    NSError *signErr = nil;
    NSDictionary *sign = QIMWCall(cred, @"/minimax-cloud/api/v1/signin/status", @"GET", nil, @[], uid, &signErr);
    if (sign) {
        for (id raw in QIArray(QIDict(sign[@"data"])[@"days"]) ?: @[]) {
            NSDictionary *d = QIDict(raw);
            if (QIBoolValue(d[@"is_today"])) todaySigned = (QIInteger(d[@"status"]) == 3);
            if (QIInteger(d[@"status"]) == 1 && QIDouble(d[@"points"]) > 0) {
                nextReward = QIDouble(d[@"points"]);   // 下次签到可得（First 状态的第一天）
                break;
            }
        }
    }

    return @{ @"ok": @YES,
              @"total": @(total), @"purchased": @(purchased), @"free": @(free),
              @"migrated": @(QIBoolValue(mem[@"is_migrated_to_op"])),
              @"planType": @(QIInteger(mem[@"plan_type"])),
              @"nearestExpiry": nearest ?: [NSNull null],
              @"soonCount": @(soonCount), @"soonCredits": @(soonCredits),
              @"detailCount": @(detailCount), @"details": details,
              @"todaySigned": @(todaySigned), @"nextReward": @(nextReward),
              @"region": cred[@"region"] };
}

+ (NSString *)sessionStatusText {
    NSError *e = nil;
    NSDictionary *cred = QIMWCredential(NO, &e);
    if (!cred) return [NSString stringWithFormat:@"未登录 · %@", e.localizedDescription ?: @"等待客户端登录"];
    double expMs = QIDouble(cred[@"expMs"]);
    NSDate *exp = [NSDate dateWithTimeIntervalSince1970:expMs / 1000.0];
    NSTimeInterval left = [exp timeIntervalSinceNow];
    if (left <= 0) return @"本机令牌已到期 · 刷新看板可自动续期";
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"MM-dd HH:mm";
    return [NSString stringWithFormat:@"已登录 · %@ 令牌 %@ 到期（剩 %.0f 天）",
            cred[@"region"], [f stringFromDate:exp], left / 86400.0];
}

@end
