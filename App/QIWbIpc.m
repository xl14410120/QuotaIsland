#import "QIWbIpc.h"
#import <CommonCrypto/CommonCrypto.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/time.h>
#import <unistd.h>
#import <arpa/inet.h>

static NSString *QIB64URL(NSData *d) {
    NSString *s = [d base64EncodedStringWithOptions:0];
    s = [[s stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
         stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [s stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"="]];
}

static NSString *QIRandomNonce(void) {
    uint8_t b[16];
    arc4random_buf(b, sizeof(b));
    return QIB64URL([NSData dataWithBytes:b length:sizeof(b)]);
}

/// 与 app.asar 内 encodeTranscript 完全一致：5 段，每段 4 字节大端长度前缀。
static NSData *QITranscript(BOOL server, int protocol, NSString *endpoint,
                            NSString *clientNonce, NSString *serverNonce) {
    NSArray<NSString *> *parts = @[
        server ? @"wbipc-s" : @"wbipc-c",
        [@(protocol) stringValue], endpoint, clientNonce, serverNonce
    ];
    NSMutableData *out = [NSMutableData data];
    for (NSString *p in parts) {
        NSData *d = [p dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t n = (uint32_t)d.length;
        uint8_t hdr[4] = {(n >> 24) & 0xff, (n >> 16) & 0xff, (n >> 8) & 0xff, n & 0xff};
        [out appendBytes:hdr length:4];
        [out appendData:d];
    }
    return out;
}

static NSString *QIProof(NSString *ticket, BOOL server, int protocol, NSString *endpoint,
                         NSString *clientNonce, NSString *serverNonce) {
    NSData *msg = QITranscript(server, protocol, endpoint, clientNonce, serverNonce);
    NSData *key = [ticket dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, key.bytes, key.length, msg.bytes, msg.length, mac);
    return QIB64URL([NSData dataWithBytes:mac length:sizeof(mac)]);
}

static NSString *QITicketID(NSString *ticket) {
    NSData *key = [ticket dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char dig[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(key.bytes, (CC_LONG)key.length, dig);
    NSMutableString *hex = [NSMutableString stringWithCapacity:16];
    for (int i = 0; i < 8; i++) [hex appendFormat:@"%02x", dig[i]];
    return hex;
}

static NSError *QIErr(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:@"QIWbIpc" code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

#pragma mark - NDJSON over Unix socket

@interface QIWbSocket : NSObject {
    int _fd;
    NSMutableData *_buf;
}
- (BOOL)connectTo:(NSString *)path error:(NSError **)error;
- (BOOL)sendObject:(NSDictionary *)obj error:(NSError **)error;
- (nullable NSDictionary *)recvObject:(NSError **)error;
- (void)close;
@end

@implementation QIWbSocket

/// v1.7.2：ObjC ivar 默认是 0，而 0 是合法 fd（stdin）。旧版未初始化 _fd，
/// 且 connect 失败的两条路径不 close —— 客户端未运行时 connect 失败是常态，
/// 每轮刷新都会泄漏一个 fd，长时间运行会耗尽进程 fd 上限。
- (instancetype)init {
    if ((self = [super init])) _fd = -1;
    return self;
}
- (void)dealloc { [self close]; }

- (BOOL)connectTo:(NSString *)path error:(NSError **)error {
    if (_fd >= 0) [self close];          // 防御重复连接覆盖旧 fd
    _fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (_fd < 0) { if (error) *error = QIErr(10, @"无法创建 Unix socket"); return NO; }
    struct timeval tv = {8, 0};
    setsockopt(_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(_fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (path.length >= sizeof(addr.sun_path)) {
        [self close];
        if (error) *error = QIErr(11, @"IPC endpoint 路径过长"); return NO;
    }
    strlcpy(addr.sun_path, path.UTF8String, sizeof(addr.sun_path));
    if (connect(_fd, (struct sockaddr *)&addr, SUN_LEN(&addr)) != 0) {
        [self close];
        if (error) *error = QIErr(12, @"连不上 WorkBuddy 本地 IPC（客户端可能未运行）");
        return NO;
    }
    _buf = [NSMutableData data];
    return YES;
}

- (BOOL)sendObject:(NSDictionary *)obj error:(NSError **)error {
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:error];
    if (!d) return NO;
    NSMutableData *line = [NSMutableData dataWithData:d];
    [line appendBytes:"\n" length:1];
    const uint8_t *p = line.bytes;
    NSUInteger left = line.length;
    while (left > 0) {
        ssize_t n = write(_fd, p, left);
        if (n <= 0) { if (error) *error = QIErr(13, @"IPC 写入失败"); return NO; }
        p += n; left -= (NSUInteger)n;
    }
    return YES;
}

- (nullable NSDictionary *)recvObject:(NSError **)error {
    uint8_t tmp[8192];
    for (int guard = 0; guard < 512; guard++) {
        const uint8_t *bytes = _buf.bytes;
        NSUInteger len = _buf.length;
        for (NSUInteger i = 0; i < len; i++) {
            if (bytes[i] == '\n') {
                NSData *line = [_buf subdataWithRange:NSMakeRange(0, i)];
                [_buf replaceBytesInRange:NSMakeRange(0, i + 1) withBytes:NULL length:0];
                id obj = [NSJSONSerialization JSONObjectWithData:line options:0 error:error];
                return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
            }
        }
        ssize_t n = recv(_fd, tmp, sizeof(tmp), 0);
        if (n <= 0) { if (error) *error = QIErr(14, @"IPC 读取超时或断开"); return nil; }
        [_buf appendBytes:tmp length:(NSUInteger)n];
    }
    if (error) *error = QIErr(15, @"IPC 响应过大");
    return nil;
}

- (void)close {
    if (_fd >= 0) { shutdown(_fd, SHUT_RDWR); close(_fd); _fd = -1; }
}

@end

#pragma mark - Client

@implementation QIWbIpc

+ (nullable NSDictionary *)fetchSummaryForEndpointFile:(NSString *)path error:(NSError **)error {
    return [self fetchPath:@"/billing/meter/get-user-resource-summary"
              endpointFile:path body:@{} error:error];
}

+ (nullable NSDictionary *)fetchPath:(NSString *)path
                        endpointFile:(NSString *)endpointFile
                                body:(NSDictionary *)body
                               error:(NSError **)error {
    if (![path hasPrefix:@"/"] || [path containsString:@"?"] || [path containsString:@"#"] ||
        [path containsString:@".."]) {
        if (error) *error = QIErr(1, @"非法 IPC 请求路径"); return nil;
    }
    NSData *epData = [NSData dataWithContentsOfFile:endpointFile];
    if (!epData) { if (error) *error = QIErr(2, @"未找到 WorkBuddy IPC endpoint 文件"); return nil; }
    id epJSON = [NSJSONSerialization JSONObjectWithData:epData options:0 error:error];
    if (![epJSON isKindOfClass:NSDictionary.class]) return nil;
    NSString *raw = epJSON[@"endpoint"];
    NSString *ticket = epJSON[@"ticket"];
    if (![raw isKindOfClass:NSString.class] || ![ticket isKindOfClass:NSString.class]) {
        if (error) *error = QIErr(3, @"IPC endpoint 文件结构异常"); return nil;
    }
    NSString *sockPath = [raw hasPrefix:@"unix://"] ? [raw substringFromIndex:7] : raw;

    QIWbSocket *sock = [QIWbSocket new];
    NSError *e = nil;
    if (![sock connectTo:sockPath error:&e]) { if (error) *error = e; return nil; }

    NSString *cnonce = QIRandomNonce();
    NSDictionary *hello = @{
        @"type": @"session_hello", @"protocol_min": @1, @"protocol_max": @1,
        @"client_nonce": cnonce, @"ticket_id": QITicketID(ticket),
        @"client": @{@"kind": @"quota-island", @"id": @"native-app", @"version": @"0.1"}
    };
    if (![sock sendObject:hello error:&e]) { [sock close]; if (error) *error = e; return nil; }

    NSDictionary *ch = [sock recvObject:&e];
    if (!ch) { [sock close]; if (error) *error = e; return nil; }
    if (![ch[@"type"] isEqual:@"session_challenge"]) {
        [sock close]; if (error) *error = QIErr(4, @"IPC 握手：未收到 session_challenge"); return nil;
    }
    NSString *snonce = ch[@"server_nonce"];
    int protocol = [ch[@"protocol"] intValue] ?: 1;
    NSString *expect = QIProof(ticket, YES, protocol, sockPath, cnonce, snonce);
    if (![expect isEqualToString:ch[@"server_proof"] ?: @""]) {
        [sock close]; if (error) *error = QIErr(5, @"IPC 握手：server_proof 校验失败"); return nil;
    }
    NSString *clientProof = QIProof(ticket, NO, protocol, sockPath, cnonce, snonce);
    if (![sock sendObject:@{@"type": @"session_prove", @"client_proof": clientProof} error:&e]) {
        [sock close]; if (error) *error = e; return nil;
    }
    NSDictionary *ack = [sock recvObject:&e];
    if (!ack || ![ack[@"type"] isEqual:@"session_hello_ack"]) {
        [sock close]; if (error) *error = e ?: QIErr(6, @"IPC 握手：未收到 hello_ack"); return nil;
    }

    // broker/GetPipe 拿实际 channel（本机实测为 c:wb.request）
    if (![sock sendObject:@{@"jsonrpc": @"2.0", @"id": @1, @"method": @"broker/GetPipe",
                            @"params": @{@"pipe": @"wb.request"}} error:&e]) {
        [sock close]; if (error) *error = e; return nil;
    }
    NSDictionary *pipeRes = nil;
    for (int i = 0; i < 32; i++) {
        NSDictionary *r = [sock recvObject:&e];
        if (!r) break;
        if ([r[@"id"] isEqual:@1]) { pipeRes = r; break; }
    }
    if (!pipeRes) { [sock close]; if (error) *error = e ?: QIErr(7, @"IPC GetPipe 无响应"); return nil; }
    NSString *channel = pipeRes[@"result"][@"channel"] ?: @"c:wb.request";

    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&e];
    if (!bodyData) { [sock close]; if (error) *error = e; return nil; }
    NSDictionary *call = @{
        @"jsonrpc": @"2.0", @"id": @2, @"mode": @"call",
        @"method": [NSString stringWithFormat:@"%@/http.fetch", channel],
        @"params": @{
            @"method": @"POST", @"path": path,
            @"headers": @{@"content-type": @"application/json"},
            @"body_b64": [bodyData base64EncodedStringWithOptions:0]
        }
    };
    if (![sock sendObject:call error:&e]) { [sock close]; if (error) *error = e; return nil; }

    NSDictionary *fetchRes = nil;
    for (int i = 0; i < 64; i++) {
        NSDictionary *r = [sock recvObject:&e];
        if (!r) break;
        if ([r[@"id"] isEqual:@2]) { fetchRes = r; break; }
    }
    [sock close];
    if (!fetchRes) { if (error) *error = e ?: QIErr(8, @"IPC fetch 无响应"); return nil; }
    if (fetchRes[@"error"]) {
        if (error) *error = QIErr(9, @"IPC fetch 返回错误"); return nil;
    }
    NSDictionary *out = fetchRes[@"result"];
    NSInteger status = QIInteger(out[@"status"]);
    if (status != 200) {
        if (error) *error = QIErr(status, [NSString stringWithFormat:@"计费接口 HTTP %ld", (long)status]);
        return nil;
    }
    NSString *b64 = out[@"body_b64"] ?: @"";
    NSData *payload = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    id json = [NSJSONSerialization JSONObjectWithData:payload ?: [NSData data] options:0 error:&e];
    if (![json isKindOfClass:NSDictionary.class]) {
        if (error) *error = e ?: QIErr(16, @"计费接口返回无法解析"); return nil;
    }
    return json;
}

#pragma mark - Direct HTTPS channel (client not running)

+ (nullable NSDictionary *)fetchSummaryDirectToHost:(NSString *)host
                                              token:(NSString *)token
                                                uid:(NSString *)uid
                                              error:(NSError **)error {
    return [self fetchPathDirect:@"/billing/meter/get-user-resource-summary"
                            host:host token:token uid:uid body:@{} error:error];
}

+ (nullable NSDictionary *)fetchPathDirect:(NSString *)path
                                      host:(NSString *)host
                                     token:(NSString *)token
                                       uid:(NSString *)uid
                                      body:(NSDictionary *)body
                                     error:(NSError **)error {
    if (![path hasPrefix:@"/"] || [path containsString:@"?"] || [path containsString:@"#"] ||
        [path containsString:@".."]) {
        if (error) *error = QIErr(1, @"非法直连请求路径"); return nil;
    }
    if (!token.length || !uid.length) {
        if (error) *error = QIErr(20, @"直连缺少令牌或 User-Id"); return nil;
    }
    NSString *base = host;
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    NSURL *url = [NSURL URLWithString:[base stringByAppendingString:path]];
    if (!url || ![url.scheme isEqualToString:@"https"]) {
        if (error) *error = QIErr(21, @"直连地址必须是 https"); return nil;
    }
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:error];
    if (!bodyData) return nil;

    // v1.5.1：服务端直连是主通道，单次网络抖动不应让整列降级成「数据不可用」。
    // 做三次短超时尝试（仅对网络错误 / 非 200 重试；401/403 是凭据或被拒绝，立即返回）。
    // 实测国内站会拒绝不带 User-Agent 的请求（HTTP 403 / code 10085「请求不合法」），
    // 虽然 NSURLSession 默认会带 UA，这里仍显式固定，避免系统会话配置差异导致整列降级。
    NSError *lastErr = nil;
    for (NSUInteger attempt = 0; attempt < 3; attempt++) {
        if (attempt > 0) usleep(250000);   // 冷启动 DNS/TLS 抖动时给 0.25s 缓冲
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:8];
        req.HTTPMethod = @"POST";
        [req setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
        [req setValue:uid forHTTPHeaderField:@"X-User-Id"];
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
        [req setValue:@"QuotaIsland/1.5 (macOS; local-readonly)" forHTTPHeaderField:@"User-Agent"];
        req.HTTPBody = bodyData;

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.URLCache = nil;
        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData *outData = nil; __block NSHTTPURLResponse *resp = nil; __block NSError *netErr = nil;
        [[session dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            outData = d; resp = (NSHTTPURLResponse *)r; netErr = e;
            dispatch_semaphore_signal(sem);
        }] resume];
        long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 9 * NSEC_PER_SEC));
        [session invalidateAndCancel];
        // v1.7.2：超时不读 outData/resp/netErr（回调线程可能仍在写）。
        if (waited != 0) {
            lastErr = QIErr(-1001, @"服务端请求超时（9 秒无响应）");
            continue;
        }

        if (netErr) { lastErr = netErr; continue; }
        NSInteger code = resp.statusCode;
        if (code == 401) {
            if (error) *error = QIErr(code, @"令牌已失效 · 请在设置中重新导入凭据");
            return nil;
        }
        if (code == 403) {
            // 403 不一定是令牌失效：国内站对缺失客户端标识也返回 403/code 10085。
            NSString *msg = @"服务端拒绝请求 · 请重新导入凭据";
            id b = outData ? [NSJSONSerialization JSONObjectWithData:outData options:0 error:nil] : nil;
            if ([b isKindOfClass:NSDictionary.class] && QIInteger(b[@"code"]) == 10085)
                msg = @"请求被服务端拒绝 · 请重新导入凭据后重试";
            if (error) *error = QIErr(code, msg);
            return nil;
        }
        if (code != 200 || !outData) {
            lastErr = QIErr(code ?: -1,
                [NSString stringWithFormat:@"计费接口 HTTP %ld", (long)code]);
            continue;
        }
        id json = [NSJSONSerialization JSONObjectWithData:outData options:0 error:&lastErr];
        if ([json isKindOfClass:NSDictionary.class]) return json;
        break;   // 返回体格式错误，重试无意义
    }
    if (error) *error = lastErr ?: QIErr(-1, @"直连请求失败");
    return nil;
}

@end
