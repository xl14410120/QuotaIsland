#import "QITeleAgentWeb.h"

static NSString *const QITABase = @"https://agent.teleai.com.cn/superCowork/sapi";
static NSString *const QITAUserCenter = @"/user/portal/companyStore/userCenter";
static NSString *const QITAPointsDetail = @"/user/portal/points/detail";
static NSString *const QITAReferer = @"https://console.teleai.com.cn/meter/teleagent/user/portal/star-welfare";
static NSString *const QITACookiePath = @"~/.teleagent-signin/cookies.json";

@implementation QITeleAgentWeb

static NSError *QITAError(NSString *m) {
    return [NSError errorWithDomain:@"QITeleAgentWeb" code:1
                           userInfo:@{NSLocalizedDescriptionKey:m}];
}

+ (NSURL *)reloginURL { return [NSURL URLWithString:@"https://console.teleai.com.cn"]; }

/// 凭据只从本机 0600 文件现读，绝不打印、不缓存、不写日志。
static NSDictionary *QITACredentials(void) {
    NSString *p = [QITACookiePath stringByExpandingTildeInPath];
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (!d) return nil;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    if (![j isKindOfClass:NSDictionary.class]) return nil;
    NSString *ot = [j[@"operToken"] isKindOfClass:NSString.class] ? j[@"operToken"] : nil;
    NSString *op = [j[@"operationToken"] isKindOfClass:NSString.class] ? j[@"operationToken"] : nil;
    if (!ot.length || !op.length) return nil;
    return @{ @"operToken": ot, @"operationToken": op };
}

+ (NSString *)sessionStatusText {
    NSDictionary *c = QITACredentials();
    if (!c) return @"未找到本机 Cookie · 需在控制台登录后更新";
    NSString *p = [QITACookiePath stringByExpandingTildeInPath];
    NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:p error:NULL];
    NSInteger mode = [attr[NSFilePosixPermissions] integerValue] & 0777;
    return [NSString stringWithFormat:@"Cookie 已找到 · 权限 %03ld", (long)mode];
}

/// 同步 GET，返回 HTTP 状态码与 body。调用方必须按 code==200 判定业务成功。
static NSData *QITAGet(NSString *path, NSDictionary *cred, NSInteger *status) {
    NSString *cookie = [NSString stringWithFormat:@"operToken=%@; operationToken=%@",
                        cred[@"operToken"], cred[@"operationToken"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[QITABase stringByAppendingString:path]]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12];
    req.HTTPMethod = @"GET";
    [req setValue:cookie forHTTPHeaderField:@"Cookie"];
    [req setValue:cred[@"operToken"] forHTTPHeaderField:@"operToken"];
    [req setValue:@"application/json, text/plain, */*" forHTTPHeaderField:@"Accept"];
    [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                  "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        forHTTPHeaderField:@"User-Agent"];
    [req setValue:QITAReferer forHTTPHeaderField:@"Referer"];

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 12;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *body = nil; __block NSInteger st = 0;
    NSURLSessionDataTask *task = [sess dataTaskWithRequest:req
        completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        body = d;
        st = [r isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)r statusCode] : 0;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    long waited = dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)));
    [sess invalidateAndCancel];
    *status = waited == 0 ? st : -1;
    return waited == 0 ? body : nil;
}

/// 只取数值字段，手机号 / URL 等个人资料一律不透传。
+ (nullable NSDictionary *)parseUserCenter:(NSData *)ucData
                                    detail:(NSData *)detailData
                                     error:(NSError **)error {
    NSDictionary *uj = [NSJSONSerialization JSONObjectWithData:ucData options:0 error:NULL];
    NSDictionary *dj = [NSJSONSerialization JSONObjectWithData:detailData options:0 error:NULL];
    if (![uj isKindOfClass:NSDictionary.class] || ![dj isKindOfClass:NSDictionary.class]) {
        if (error) *error = QITAError(@"接口返回无法解析"); return nil;
    }
    // 信封字段不统一：userCenter 用 msg，points/detail 用 message。统一判 code。
    if ([uj[@"code"] integerValue] != 200 || [dj[@"code"] integerValue] != 200) {
        if (error) *error = QITAError([uj[@"code"] integerValue] == 401 ||
                                      [dj[@"code"] integerValue] == 401
                                      ? @"控制台会话已失效 · 需更新 Cookie"
                                      : @"接口业务错误");
        return nil;
    }
    NSDictionary *ud = [uj[@"data"] isKindOfClass:NSDictionary.class] ? uj[@"data"] : nil;
    NSDictionary *dd = [dj[@"data"] isKindOfClass:NSDictionary.class] ? dj[@"data"] : nil;
    if (!ud || !dd) { if (error) *error = QITAError(@"接口数据字段缺失"); return nil; }

    // 主余额是字符串，必须 parseFloat；缺失 / 非数字一律拒绝，不当 0。
    id balRaw = ud[@"current_points_balance"];
    if (![balRaw isKindOfClass:NSString.class] || ![balRaw length]) {
        if (error) *error = QITAError(@"积分余额字段缺失"); return nil;
    }
    double balance = [balRaw doubleValue];
    double detailBalance = [dd[@"pointsBalance"] isKindOfClass:NSNumber.class]
                         ? [dd[@"pointsBalance"] doubleValue] : NAN;
    // v1.9.2：余额归零是合法状态（积分用光），不是异常。旧版 `balance > 0`
    // 把 0 判成「两处余额不一致」，误导用户。改为：余额必须非负且两处一致；
    // 0 且两处都为 0 时正常显示 0，负数 / 非有限 / 不一致仍拒绝。
    if (!isfinite(balance) || balance < 0 || !isfinite(detailBalance) ||
        fabs(balance - detailBalance) > 0.01) {
        if (error) *error = QITAError(@"两处余额不一致 · 拒绝写入"); return nil;
    }

    NSArray *acts = [ud[@"activities"] isKindOfClass:NSArray.class] ? ud[@"activities"] : @[];
    NSDictionary *act = acts.count && [acts[0] isKindOfClass:NSDictionary.class] ? acts[0] : nil;
    double granted = 0, remainPct = NAN;
    NSInteger expireDays = 0;
    if (act) {
        id gr = act[@"total_activity_points"];
        granted = [gr isKindOfClass:NSNumber.class] ? [gr doubleValue]
                : ([gr isKindOfClass:NSString.class] ? [gr doubleValue] : 0);
        id rp = act[@"usage_percent"];   // 字符串带 %，且是「剩余%」
        if ([rp isKindOfClass:NSString.class]) remainPct = [[rp stringByReplacingOccurrencesOfString:@"%"
                                                              withString:@""] doubleValue];
        id ed = act[@"expire_days"];
        expireDays = [ed isKindOfClass:NSNumber.class] ? [ed integerValue] : 0;
    }
    if (!(granted > 0) || !isfinite(remainPct) || remainPct < 0 || remainPct > 100) {
        if (error) *error = QITAError(@"活动汇总字段缺失 · 拒绝写入"); return nil;
    }

    // 逐包明细：只在 campaign.active[].subItems[] 里，桌面端的 type!="campaign" 过滤不要照抄。
    NSArray *groups = [dd[@"groups"] isKindOfClass:NSArray.class] ? dd[@"groups"] : @[];
    NSMutableArray *packages = [NSMutableArray array];
    double packageSum = 0, rollout30 = 0, usedQuota = 0, totalQuota = 0;
    NSDate *nearest = nil;
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    fmt.timeZone = [NSTimeZone localTimeZone];
    for (NSDictionary *g in groups) {
        if (![g isKindOfClass:NSDictionary.class]) continue;
        for (NSDictionary *box in (NSArray *)(g[@"active"] ?: @[])) {
            if (![box isKindOfClass:NSDictionary.class]) continue;
            NSArray *subs = [box[@"subItems"] isKindOfClass:NSArray.class] ? box[@"subItems"] : @[];
            for (NSDictionary *s in subs) {
                if (![s isKindOfClass:NSDictionary.class]) continue;
                id bl = s[@"balance"];
                double b = [bl isKindOfClass:NSNumber.class] ? [bl doubleValue]
                         : ([bl isKindOfClass:NSString.class] ? [bl doubleValue] : NAN);
                if (!isfinite(b) || b <= 0) continue;   // 余额为 0 的包不参与临期
                NSString *name = [s[@"name"] isKindOfClass:NSString.class] ? s[@"name"] : @"积分包";
                NSString *endText = [s[@"effectiveEnd"] isKindOfClass:NSString.class] ? s[@"effectiveEnd"] : nil;
                NSString *code = [s[@"planCode"] isKindOfClass:NSString.class] ? s[@"planCode"] : @"";
                NSDate *end = endText ? [fmt dateFromString:endText] : nil;
                NSTimeInterval left = end ? end.timeIntervalSinceNow : 0;
                if (left > 0 && (!nearest || end.timeIntervalSince1970 < nearest.timeIntervalSince1970))
                    nearest = end;
                if (left > 0 && left <= 30 * 86400) rollout30 += b;
                // 同时输出 Qoder 逐包浮层期望的字段名，复用 QIQoderExpiryInfo 与悬浮绘制。
                id tq = s[@"totalQuota"];
                double cap = [tq isKindOfClass:NSNumber.class] ? [tq doubleValue] : b;
                double ms = end ? end.timeIntervalSince1970 * 1000.0 : 0;
                [packages addObject:@{ @"name":name, @"balance":@(b), @"code":code,
                                       @"effectiveEnd":endText ?: @"",
                                       @"expireAt":end ?: [NSNull null],
                                       @"is_active":@YES,
                                       @"expires_at":@(ms),
                                       @"remaining_value":@(b),
                                       @"limit_value":@(cap),
                                       @"source":name }];
                packageSum += b;
            }
            id uq = box[@"usedQuota"], tq = box[@"totalQuota"];
            if ([uq isKindOfClass:NSNumber.class]) usedQuota = [uq doubleValue];
            if ([tq isKindOfClass:NSNumber.class]) totalQuota = [tq doubleValue];
        }
    }
    // 闭合校验：逐包剩余之和必须等于总余额，否则拒绝写入。
    if (fabs(packageSum - balance) > 0.01) {
        if (error) *error = QITAError(@"逐包剩余与总余额不闭合 · 拒绝写入"); return nil;
    }
    // usedQuota + balance == totalQuota（聚合口径），不闭合则丢弃该维度，不影响主数值。
    BOOL aggregateClosed = (totalQuota > 0 && fabs(usedQuota + balance - totalQuota) <= 0.01);
    if (!aggregateClosed) { usedQuota = 0; totalQuota = 0; }

    return @{
        @"remaining": @(balance),
        @"totalGranted": @(granted),
        @"usedQuota": @(usedQuota),
        @"totalQuota": @(totalQuota),
        @"remainPercent": @(remainPct),
        @"usedPercent": @(100 - remainPct),
        @"planName": [ud[@"plan_display_name"] isKindOfClass:NSString.class] ? ud[@"plan_display_name"] : @"未知",
        @"expireDays": @(expireDays),
        @"nearestExpiry": nearest ?: [NSNull null],
        @"rollout30": @(rollout30),
        @"packageCount": @(packages.count),
        @"detail": [packages copy],
        @"balanceCrossCheck": @(detailBalance),
    };
}

+ (nullable NSDictionary *)fetchCredits:(NSError **)error {
    if (getenv("QI_TEST_TELEAGENT_WEB_FAIL")) {
        if (error) *error = QITAError(@"控制台会话已失效 · 需更新 Cookie"); return nil;
    }
    NSDictionary *cred = QITACredentials();
    if (!cred) { if (error) *error = QITAError(@"未找到本机 Cookie · 需在控制台登录后更新"); return nil; }

    NSInteger s1 = 0, s2 = 0;
    NSData *b1 = QITAGet(QITAUserCenter, cred, &s1);
    if (s1 == 401 || s1 == 403) {
        if (error) *error = QITAError(@"控制台会话已失效 · 需更新 Cookie"); return nil;
    }
    if (s1 != 200 || !b1.length) {
        if (error) *error = QITAError([NSString stringWithFormat:@"用户中心 HTTP %ld", (long)s1]); return nil;
    }
    NSData *b2 = QITAGet(QITAPointsDetail, cred, &s2);
    if (s2 == 401 || s2 == 403) {
        if (error) *error = QITAError(@"控制台会话已失效 · 需更新 Cookie"); return nil;
    }
    if (s2 != 200 || !b2.length) {
        if (error) *error = QITAError([NSString stringWithFormat:@"积分明细 HTTP %ld", (long)s2]); return nil;
    }
    return [self parseUserCenter:b1 detail:b2 error:error];
}

@end
