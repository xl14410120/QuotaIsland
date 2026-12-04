#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// v1.5.6：Qoder CN 官网逐包用量（只读）。
///
/// 为什么需要第二条通道：官方 Agent SDK 的 get_usage_info 只返回账号套餐级的
/// expiresAt 哨兵与汇总 addOnQuota，服务端本就不下发逐包数组。用户官网后台
/// /account/usage 页面里的逐包效期来自
///   GET https://qoder.com.cn/api/v2/me/usages/big_model_credits
/// 返回的 resource_package_quota.quota_detail[]。该接口用浏览器会话 Cookie
/// （qoder_session_cookie）鉴权，与 CLI 登录态不互通。
///
/// 凭据模型：Chrome 把 v10 Cookie 用「Chrome Safe Storage」主密钥加密；
/// 主密钥只需用户授权一次，随后持久化到本 App 自己的 0600 文件。之后每次刷新
/// 都重新读取 Chrome 当前 Cookie，自动跟随浏览器重新登录，永不再次弹窗。
/// v1.8.0：官网会话 Cookie 为一次性 7 天 Max-Age（阿里云 SSO 登录后签发），
/// 实测不存在静默续期路径。Chrome 客户端到期会删除 Cookie 行，但服务端会话
/// 可能仍存活；因此解密后的 Cookie 会缓存到本 App 自己的 0600 文件
/// （qoder-web-session，与主密钥同级保护），Chrome 不可用/已过期/值被服务端
/// 拒绝时用缓存继续实测；401 记录被拒绝值，同值缓存清除、异值缓存保留。
/// 缓存只含 Cookie 本身，不进日志。
@interface QIQoderWeb : NSObject

/// 同步取数，必须在后台队列调用（QIStore 的 _queue）。
/// 成功返回：
///   ok / packageCount / nearestExpiry(NSDate 或 NSNull) / soonCount / soonCredits
///   used / total / remaining / percentage / cookieExpires(NSDate 或 NSNull)
///   detail（v1.6.3：quota_detail[] 原样透出，供方案 G 逐笔到期聚合）
/// detail 每项含 unit / source / status / id / expires_at(毫秒 UTC) /
///   usage_percentage / remaining_value / limit_value / used_value / is_active；
/// expires_at 为 0 或 9999-12-31 哨兵时表示无固定到期。
/// 该字段来自同一次请求，v1.6.3 复用它实现到期浮层，不新增任何网络请求。
/// 失败返回 nil 并填充 error（数值不闭合、会话失效、无授权等），调用方不得显示旧值。
+ (nullable NSDictionary *)fetchPackageUsage:(NSError **)error;

/// 不联网的状态描述，供设置/自检显示。
+ (NSString *)sessionStatusText;

/// 一次性显式授权：读取 Chrome Safe Storage 并落盘 0600。会触发系统授权框，
/// 只能由用户主动触发（自检模式 / 设置按钮），静默刷新路径绝不调用。
+ (BOOL)authorizeInteractively:(NSError **)error;

/// v1.8.0：App 内续期窗口登录成功后，把 harvested 的会话 Cookie 写入自缓存，
/// 后续刷新优先 Chrome、Chrome 无可用副本时用该缓存。expiry 可为 nil（未知）。
+ (void)adoptSessionCookieHeader:(NSString *)header expiry:(nullable NSDate *)expiry;

/// v1.8.0 自检钩子：返回当前可用 Cookie header（Chrome 优先，缓存兜底），
/// 仅供 qodersso 探针注入 WKWebView 验证收割管线，不进日志、不联网。
+ (nullable NSString *)probeCurrentCookieHeader;

@end

NS_ASSUME_NONNULL_END
