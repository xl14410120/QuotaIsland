#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// v1.6.7：TRAE CN 积分看板（只读）。
///
/// 取数通道来自《Trae 积分看板-数据获取技术文档》：
///   POST https://api.trae.cn/trae/api/v2/pay/ide_user_ent_usage
///   body {"require_usage":true,"req_source":1}
///   鉴权 = Chrome 里 trae.cn 域的登录 Cookie（sessionid 等）。
/// 桌面端 ~/.trae-cn/trae-jwt-token 不是网关认可的 IDE JWT（401），
/// 客户端真实 JWT 被自定义加密，因此走浏览器会话 Cookie 方案 A。
///
/// 凭据模型与 QIQoderWeb 完全一致：Chrome v10 Cookie 用「Chrome Safe Storage」
/// 主密钥加密；主密钥只需授权一次、持久化到本 App 自己的 0600 文件，Qoder 与
/// TRAE 共用同一份。每次刷新重新读取 Chrome 当前 Cookie，自动跟随浏览器续期。
/// Cookie 只在内存中使用，不写盘、不进日志、不提交仓库。
@interface QITraeWeb : NSObject

/// 同步取数，必须在后台队列调用（QIStore 的 _queue）。
/// 成功返回：
///   ok / total / remaining / consumed / ratio(0~100，已用百分比)
///   packCount / nearestExpiry(NSDate 或 NSNull) / nearestName
///   soonCount / soonCredits（30 天内到期的活跃包，按剩余积分累加）
///   cookieExpires(NSDate 或 NSNull) / detail（逐包原样，供浮层/自检）
/// 失败返回 nil 并填充 error（会话失效、字段缺失、数值不闭合、网络失败等），
/// 调用方不得显示旧值。
+ (nullable NSDictionary *)fetchCredits:(NSError **)error;

/// 不联网的状态描述，供设置/自检显示（与 Qoder 共用主密钥）。
+ (NSString *)sessionStatusText;

@end

NS_ASSUME_NONNULL_END
