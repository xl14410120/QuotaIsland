#import "QIMonkeyCodeWeb.h"
#import "QICommon.h"

static NSString *const QIMCBase = @"https://monkeycode-ai.com";   // 裸域；www. 证书无 SAN

static NSError *QIMCError(NSString *msg) {
    return [NSError errorWithDomain:@"QIMonkeyCodeWeb" code:1
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

#pragma mark - 凭据（明文 Cookie，现取现用，只读，不打印 token）

/// 桌面端明文 Cookie 快照。精确 name + domain + 未过期，禁止模糊匹配。
/// 文件可能正被客户端重写：读/解析失败重试 2 次（间隔 200ms），绝不写该文件。
static NSString *QIMCSessionToken(NSError **error) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/com.chaitin.baizhi.monkeycode/monkeycode-cookies.json"];
    NSArray *items = nil;
    for (int attempt = 0; attempt < 3; attempt++) {
        NSData *d = [NSData dataWithContentsOfFile:path];
        id obj = d.length ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
        if ([obj isKindOfClass:NSArray.class]) { items = obj; break; }
        if (attempt < 2) [NSThread sleepForTimeInterval:0.2];
    }
    if (!items) {
        if (error) *error = QIMCError(@"未找到 MonkeyCode 会话 · 请在 MonkeyCode 客户端登录");
        return nil;
    }
    NSDate *now = [NSDate date];
    for (id raw in items) {
        NSDictionary *c = QIDict(raw);
        if (![[c[@"name"] description] isEqualToString:@"monkeycode_ai_session"]) continue;
        if (![[c[@"domain"] description] isEqualToString:@"monkeycode-ai.com"]) continue;
        NSString *expStr = QIStr(c[@"expires"]);
        if (expStr.length) {
            NSString *iso = [expStr stringByReplacingOccurrencesOfString:@"Z" withString:@"+00:00"];
            NSDateFormatter *f = [NSDateFormatter new];
            f.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSSSSZZZZZ";
            f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            NSDate *exp = [f dateFromString:iso];
            if (!exp) {
                f.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZZZZZ";
                exp = [f dateFromString:iso];
            }
            if (exp && [exp compare:now] == NSOrderedAscending) {
                if (error) *error = QIMCError(@"MonkeyCode 会话已过期 · 请重新登录");
                return nil;
            }
        }
        NSString *token = QIStr(c[@"value"]);
        if (token.length) return token;   // 只在内存流转，绝不打印
    }
    if (error) *error = QIMCError(@"未找到有效的 MonkeyCode 会话 Cookie · 请重新登录");
    return nil;
}

#pragma mark - HTTP（裸域 + Cookie，唯一必需头）

/// 返回 data 字典；401 纯文本 / 404 / code!=0 / 非 JSON 都分类成明确错误。
/// allowRetry 仅用于网络抖动（同参数重试一次），401 绝不重试。
static NSDictionary *_Nullable QIMCGet(NSString *token, NSString *path,
                                       BOOL allowRetry, NSError **error) {
    NSString *urlStr = [QIMCBase stringByAppendingPathComponent:path];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) { if (error) *error = QIMCError(@"MonkeyCode 地址无效"); return nil; }
    for (int attempt = 0; attempt < (allowRetry ? 2 : 1); attempt++) {
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
        req.HTTPMethod = @"GET";
        [req setValue:[NSString stringWithFormat:@"monkeycode_ai_session=%@", token]
      forHTTPHeaderField:@"Cookie"];
        [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
        [req setValue:@"QuotaIsland/1.8.4" forHTTPHeaderField:@"User-Agent"];

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.URLCache = nil;
        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData *body = nil; __block NSInteger status = 0; __block NSError *netErr = nil;
        [[session dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            body = d; netErr = e;
            status = [r isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)r statusCode] : 0;
            dispatch_semaphore_signal(sem);
        }] resume];
        long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(21 * NSEC_PER_SEC)));
        [session invalidateAndCancel];
        if (waited != 0) {
            if (attempt == 0 && allowRetry) continue;
            if (error) *error = QIMCError(@"MonkeyCode 接口超时（21 秒无响应）"); return nil;
        }
        if (netErr) {
            if (attempt == 0 && allowRetry) continue;
            if (error) *error = QIMCError([NSString stringWithFormat:@"MonkeyCode 接口失败：%@",
                                          netErr.localizedDescription]); return nil;
        }
        if (status == 401) {   // 纯文本 Unauthorized，不按 JSON 解析、不重试
            if (error) *error = QIMCError(@"MonkeyCode 会话已过期 · 请重新登录");
            return nil;
        }
        if (status == 404) {
            if (error) *error = QIMCError(@"MonkeyCode 接口 404 · 路径或部署版本不符"); return nil;
        }
        if (status != 200 || !body.length) {
            if (attempt == 0 && allowRetry) continue;
            if (error) *error = QIMCError([NSString stringWithFormat:@"MonkeyCode 接口 HTTP %ld",
                                          (long)status]); return nil;
        }
        id obj = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
        NSDictionary *j = QIDict(obj);
        if (!j) {   // 代理拦截页等：判响应异常，绝不是 0 积分
            if (error) *error = QIMCError(@"MonkeyCode 响应异常（非 JSON）"); return nil;
        }
        NSInteger code = QIInteger(j[@"code"]);
        if (code != 0) {
            NSString *msg = QIStr(j[@"message"]) ?: @"业务错误";
            if (error) *error = QIMCError([NSString stringWithFormat:@"MonkeyCode %@", msg]);
            return nil;
        }
        NSDictionary *data = QIDict(j[@"data"]);
        if (!data) {
            if (error) *error = QIMCError(@"MonkeyCode 数据字段缺失"); return nil;
        }
        return data;
    }
    if (error) *error = QIMCError(@"MonkeyCode 接口失败");
    return nil;
}

#pragma mark - 取数

@implementation QIMonkeyCodeWeb

+ (NSDictionary *)fetchCredits:(NSError **)error {
    NSString *token = QIMCSessionToken(error);
    if (!token) return nil;

    NSDictionary *w = QIMCGet(token, @"/api/v1/users/wallet", YES, error);
    if (!w) return nil;

    // balance 必须存在、为整数、非负。QIHasNumber 区分「缺失」与「真实 0」。
    id balRaw = w[@"balance"];
    if (!QIHasNumber(balRaw)) {
        if (error) *error = QIMCError(@"MonkeyCode 积分字段缺失 · 拒绝写入"); return nil;
    }
    double balD = QIDouble(balRaw);
    if (balD < 0) {
        if (error) *error = QIMCError(@"MonkeyCode 积分为负 · 拒绝写入"); return nil;
    }
    long long balance = (long long)balD;
    double remaining = balance / 1000.0;
    NSUInteger display = (NSUInteger)ceil(remaining);   // 官方 UI 口径

    // 每日 Token：limit>0 时校验 0<=balance<=limit，否则只当不适用。
    double dtLimit = QIDouble(w[@"daily_token_limit"]);
    double dtBal = QIDouble(w[@"daily_token_balance"]);
    BOOL dtValid = !(dtLimit > 0 && (dtBal < 0 || dtBal > dtLimit));

    // 辅助接口：账号指纹 / 订阅档位 / 今日签到，失败不致命。
    NSString *userId = @"", *userName = @"", *plan = @"";
    BOOL autoRenew = NO, checkedIn = NO;
    NSError *auxErr = nil;
    NSDictionary *st = QIMCGet(token, @"/api/v1/users/status", NO, &auxErr);
    if (st) {
        NSDictionary *u = QIDict(st[@"user"]);
        userId = QIStr(u[@"id"]) ?: @"";
        userName = QIStr(u[@"name"]) ?: @"";
    }
    auxErr = nil;
    NSDictionary *sub = QIMCGet(token, @"/api/v1/users/subscription", NO, &auxErr);
    if (sub) { plan = QIStr(sub[@"plan"]) ?: @""; autoRenew = QIBoolValue(sub[@"auto_renew"]); }
    auxErr = nil;
    NSDictionary *ci = QIMCGet(token, @"/api/v1/users/wallet/checkin", NO, &auxErr);
    if (ci) checkedIn = QIBoolValue(ci[@"checked_in"]);

    return @{ @"ok": @YES,
              @"balanceRaw": @(balance),
              @"remaining": @(remaining),
              @"display": @(display),
              @"dailyTokenBalance": @(dtBal),
              @"dailyTokenLimit": @(dtLimit),
              @"dailyTokenValid": @(dtValid),
              @"userId": userId, @"userName": userName,
              @"plan": plan, @"autoRenew": @(autoRenew), @"checkedIn": @(checkedIn) };
}

+ (NSString *)sessionStatusText {
    NSError *e = nil;
    NSString *token = QIMCSessionToken(&e);
    if (!token) return [NSString stringWithFormat:@"未登录 · %@", e.localizedDescription ?: @"等待客户端登录"];
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/com.chaitin.baizhi.monkeycode/monkeycode-cookies.json"];
    NSArray *items = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path]
                                                    options:0 error:NULL];
    NSString *expStr = @"";
    for (id raw in items ?: @[]) {
        NSDictionary *c = QIDict(raw);
        if ([[c[@"name"] description] isEqualToString:@"monkeycode_ai_session"] &&
            [[c[@"domain"] description] isEqualToString:@"monkeycode-ai.com"]) {
            expStr = QIStr(c[@"expires"]) ?: @""; break;
        }
    }
    return expStr.length
        ? [NSString stringWithFormat:@"已登录 · 会话至 %@", expStr]
        : @"已登录 · 本地会话有效";
}

@end
