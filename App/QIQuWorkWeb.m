#import "QIQuWorkWeb.h"
#import "QICommon.h"   // v1.7.2：JSON 类型安全取值
#import <sqlite3.h>
#include <stdlib.h>

static NSString *const QIQuWorkBase = @"https://llm.rrzu.com";

static NSString *QIQuWorkDBPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/qurwork-desktop/qurwork-desktop.sqlite"];
}

static NSError *QIQWError(NSString *msg) {
    return [NSError errorWithDomain:@"QIQuWorkWeb" code:1
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

/// QuWork 的积分是字符串（2 位小数），但也可能随版本变成 NSNumber。
/// 用 strtod + endptr 严格校验，避免把 "—" / "" 悄悄当成 0 显示。
static BOOL QIQWNumber(id v, double *out) {
    if ([v isKindOfClass:NSNumber.class]) { *out = [(NSNumber *)v doubleValue]; return YES; }
    if (![v isKindOfClass:NSString.class]) return NO;
    NSString *s = [(NSString *)v stringByTrimmingCharactersInSet:
                   NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length) return NO;
    const char *c = s.UTF8String;
    char *end = NULL;
    double d = strtod(c, &end);
    if (end == c || *end != '\0') return NO;
    *out = d;
    return YES;
}

#pragma mark - 本机会话（只读 sqlite）

/// 打开客户端 sqlite 取 accessToken 与 expiresAt（毫秒）。
/// 客户端持有写锁 / 目录受限导致普通 READONLY 读不出时，退回 immutable URI
/// 快照；全程只读，不创建 WAL / SHM 文件、不改写任何一行，令牌只在内存里。
static NSDictionary *QIQuWorkSession(NSError **error) {
    NSString *path = QIQuWorkDBPath();
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:path]) {
        if (error) *error = QIQWError(@"本机未找到 QuWork 登录会话 · 请打开客户端登录");
        return nil;
    }

    // 「打开 + 查询」必须作为一个整体来判断能否读取：在 macOS 受保护目录、
    // 客户端持有写锁或目录不可写时，sqlite3_open_v2 会返回 SQLITE_OK，
    // 但直到 sqlite3_prepare_v2 真正去读文件时才报 "unable to open database
    // file"。只判断 open 的返回码会让回退永远不触发（v1.7.0 实测修复）。
    // 因此 prepare 失败同样进入下一种方式：普通只读 → immutable URI 快照。
    // 两种方式全程只读，都不创建 WAL / SHM、不改写任何一行。
    NSString *immutableURI = [NSString stringWithFormat:@"file:%@?immutable=1", path];
    const char *paths[2] = { path.fileSystemRepresentation, immutableURI.UTF8String };
    int flags[2] = { SQLITE_OPEN_READONLY,
                     SQLITE_OPEN_READONLY | SQLITE_OPEN_URI };
    NSString *raw = nil, *lastWhy = nil;
    BOOL queried = NO;      // 查询是否真正执行成功（raw 为空表示表里没有该行）
    for (int i = 0; i < 2 && !queried; i++) {
        sqlite3 *db = NULL;
        int rc = sqlite3_open_v2(paths[i], &db, flags[i], NULL);
        if (rc != SQLITE_OK || !db) {
            lastWhy = db ? [NSString stringWithUTF8String:sqlite3_errmsg(db)]
                         : @"无法打开数据库";
            if (db) sqlite3_close(db);
            continue;
        }
        sqlite3_stmt *st = NULL;
        rc = sqlite3_prepare_v2(db, "SELECT session_json FROM auth_session WHERE id = 1",
                                -1, &st, NULL);
        if (rc != SQLITE_OK || !st) {
            lastWhy = [NSString stringWithUTF8String:sqlite3_errmsg(db)];
            sqlite3_close(db);
            continue;
        }
        if (sqlite3_step(st) == SQLITE_ROW) {
            const unsigned char *t = sqlite3_column_text(st, 0);
            if (t) raw = [NSString stringWithUTF8String:(const char *)t];
        }
        sqlite3_finalize(st);
        sqlite3_close(db);
        queried = YES;
    }
    if (!queried) {
        if (error) *error = QIQWError([NSString stringWithFormat:
                                      @"本机会话表读取失败：%@", lastWhy ?: @"无法读取"]);
        return nil;
    }
    if (!raw.length) {
        if (error) *error = QIQWError(@"本机登录会话已失效 · 请打开 QuWork 客户端重新登录");
        return nil;
    }
    NSError *jsonErr = nil;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:
                       [raw dataUsingEncoding:NSUTF8StringEncoding] options:0 error:&jsonErr];
    if (![d isKindOfClass:NSDictionary.class]) {
        if (error) *error = QIQWError(@"本机登录会话格式异常 · 请重新登录 QuWork 客户端");
        return nil;
    }
    NSString *tok = d[@"accessToken"];
    if (![tok isKindOfClass:NSString.class] || !tok.length) {
        if (error) *error = QIQWError(@"本机登录令牌缺失 · 请打开 QuWork 客户端重新登录");
        return nil;
    }
    return @{ @"token": tok, @"expiresAt": QINumber(d[@"expiresAt"]) ?: @0 };
}

#pragma mark - 只读 GET

/// 统一的 GET 封装。QuWork 鉴权失败返回 HTTP 200 + success:false，
/// 因此不能只看状态码；405 是阿里云高防对海外来源 IP 的地域拦截。
static NSDictionary *QIQuWorkGET(NSString *path, NSString *token, NSError **error) {
    NSURL *url = [NSURL URLWithString:[QIQuWorkBase stringByAppendingString:path]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12];
    req.HTTPMethod = @"GET";
    [req setValue:[@"Bearer " stringByAppendingString:token]
        forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"QuWorkDesktop" forHTTPHeaderField:@"User-Agent"];

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 12;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *body = nil; __block NSInteger status = 0; __block NSError *netErr = nil;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
        completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            body = d; netErr = e;
            status = [r isKindOfClass:NSHTTPURLResponse.class]
                   ? [(NSHTTPURLResponse *)r statusCode] : 0;
            dispatch_semaphore_signal(sem);
        }];
    [task resume];
    // v1.7.2：超时后回调块可能仍在写 body/status/netErr；按 wait 返回值区分，
    // 超时路径不再读这三个槽位，避免与回调线程的数据竞争。
    long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)));
    [session invalidateAndCancel];
    if (waited != 0) {
        if (error) *error = QIQWError(@"接口请求超时（15 秒无响应）");
        return nil;
    }

    if (netErr) {
        if (error) *error = QIQWError([NSString stringWithFormat:@"接口连接失败：%@",
                                       netErr.localizedDescription]);
        return nil;
    }
    if (status == 405) {
        if (error) *error = QIQWError(@"来源网络地域受限 · 需中国大陆网络");
        return nil;
    }
    if (status != 200 || !body.length) {
        if (error) *error = QIQWError([NSString stringWithFormat:@"接口 HTTP %ld",
                                       (long)status]);
        return nil;
    }
    NSError *jsonErr = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:body options:0 error:&jsonErr];
    if (![obj isKindOfClass:NSDictionary.class]) {
        // WAF 拦截页是 HTML，走不到 JSON 解析；这里统一归为「响应异常」。
        if (error) *error = QIQWError(@"接口响应异常 · 可能被网络防护拦截");
        return nil;
    }
    NSDictionary *o = obj;
    if (!QIBoolValue(o[@"success"])) {
        NSString *m = [o[@"message"] isKindOfClass:NSString.class] ? o[@"message"] : @"";
        NSString *reason;
        if ([m containsString:@"认证"] || [m containsString:@"未登录"])
            reason = @"登录态已失效 · 请打开 QuWork 客户端重新登录";
        else if ([m containsString:@"权限不足"])
            reason = @"接口权限不足 · 普通账户不可访问";
        else
            reason = [NSString stringWithFormat:@"接口返回失败：%@",
                      m.length ? m : @"success=false"];
        if (error) *error = QIQWError(reason);
        return nil;
    }
    return o;
}

#pragma mark - 取数

@implementation QIQuWorkWeb

+ (NSDictionary *)fetchCredits:(NSError **)error {
    // 自检钩子：注入一次会话失效，验证降级文案；生产环境无此变量，零开销。
    if (getenv("QI_TEST_QUWORK_FAIL")) {
        if (error) *error = QIQWError(@"登录态已失效 · 请打开 QuWork 客户端重新登录");
        return nil;
    }

    NSDictionary *session = QIQuWorkSession(error);
    if (!session) return nil;
    NSString *token = session[@"token"];

    NSDictionary *resp = QIQuWorkGET(@"/api/user/self", token, error);
    if (!resp) return nil;
    NSDictionary *data = [resp[@"data"] isKindOfClass:NSDictionary.class] ? resp[@"data"] : nil;
    NSDictionary *pe = [data[@"points_entitlement"] isKindOfClass:NSDictionary.class]
                     ? data[@"points_entitlement"] : nil;
    if (!pe) {
        if (error) *error = QIQWError(@"接口缺少 points_entitlement 字段");
        return nil;
    }

    double total = 0, permanent = 0, limited = 0;
    if (!QIQWNumber(pe[@"total_points"], &total) ||
        !QIQWNumber(pe[@"permanent_points"], &permanent) ||
        !QIQWNumber(pe[@"limited_points"], &limited)) {
        if (error) *error = QIQWError(@"积分字段格式异常 · 接口结构可能已变更");
        return nil;
    }
    // 文档给出的恒等关系：total == permanent + limited（2 位小数）。
    if (fabs(total - permanent - limited) > 0.011) {
        if (error) *error = QIQWError([NSString stringWithFormat:
            @"积分数值不闭合：%.2f ≠ %.2f + %.2f", total, permanent, limited]);
        return nil;
    }
    if (total < 0 || permanent < 0 || limited < 0) {
        if (error) *error = QIQWError(@"积分数值异常（负值）");
        return nil;
    }

    NSString *planName = @"";
    id planExpires = [NSNull null];
    id sub = pe[@"active_subscription"];
    if ([sub isKindOfClass:NSDictionary.class]) {
        NSDictionary *s = sub;
        if ([s[@"planName"] isKindOfClass:NSString.class]) planName = s[@"planName"];
        if ([s[@"expiresAt"] isKindOfClass:NSString.class]) planExpires = s[@"expiresAt"];
    }

    // 签到状态是可选维度：失败不影响主数值，只把第 4 行降级为「未知」。
    // 绝不调用 /daily-reward/claim（写操作，会真实签到）。
    BOOL dailyOK = NO, claimed = NO;
    NSInteger days = 0;
    NSError *dailyErr = nil;
    NSDictionary *daily = QIQuWorkGET(@"/api/user/daily-reward/status", token, &dailyErr);
    NSDictionary *dd = [daily[@"data"] isKindOfClass:NSDictionary.class] ? daily[@"data"] : nil;
    if (daily && dd) {
        dailyOK = YES;
        claimed = QIBoolValue(dd[@"claimed"]);
        days = QIInteger(dd[@"consecutive_days"]);
    }

    double ms = QIDouble(session[@"expiresAt"]);
    NSDate *tokenExpires = ms > 0
        ? [NSDate dateWithTimeIntervalSince1970:ms / 1000.0] : nil;   // 毫秒 → 秒

    return @{
        @"ok": @YES,
        @"total": @(total),
        @"permanent": @(permanent),
        @"limited": @(limited),
        @"planName": planName,
        @"planExpiresAt": planExpires,
        @"claimed": @(claimed),
        @"consecutiveDays": @(days),
        @"dailyAvailable": @(dailyOK),
        @"tokenExpires": tokenExpires ?: [NSNull null],
        @"requestCount": @(QIInteger(data[@"request_count"])),
    };
}

+ (NSString *)sessionStatusText {
    NSString *path = QIQuWorkDBPath();
    if (![NSFileManager.defaultManager fileExistsAtPath:path])
        return @"本机未找到 QuWork 客户端数据库";
    NSError *e = nil;
    NSDictionary *s = QIQuWorkSession(&e);
    if (!s) return [NSString stringWithFormat:@"登录会话不可用：%@",
                    e.localizedDescription ?: @"未知原因"];
    double ms = QIDouble(s[@"expiresAt"]);
    if (ms <= 0) return @"本机登录会话可用 · 有效期未知";
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:ms / 1000.0];
    NSTimeInterval left = [d timeIntervalSinceNow];
    if (left <= 0) return @"本机登录令牌已过期 · 请重新登录客户端";
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"MM-dd HH:mm";
    f.timeZone = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
    return [NSString stringWithFormat:@"本机登录会话可用 · 令牌 %@ 到期（剩 %.0f 天）",
            [f stringFromDate:d], left / 86400.0];
}

@end
