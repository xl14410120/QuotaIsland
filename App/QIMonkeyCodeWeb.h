#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// v1.8.4：MonkeyCode（猴哥）积分看板（严格只读）。
///
/// 取数通道来自《MonkeyCode 账号积分取数技术文档》（2026-11-26 本机实测）：
///   GET https://monkeycode-ai.com/api/v1/users/wallet          → data.balance（★积分余额，毫积分）
///   GET /api/v1/users/status                                   → user.id / name（账号指纹）
///   GET /api/v1/users/subscription                             → plan / auto_renew
///   GET /api/v1/users/wallet/checkin                           → checked_in（今日是否已签）
/// 主域：**必须裸域** monkeycode-ai.com；www. 子域证书无 SAN，实测 TLS 失败（curl exit 60）。
///
/// 凭据：~/Library/Application Support/com.chaitin.baizhi.monkeycode/monkeycode-cookies.json
///   明文 JSON 数组，取 name == "monkeycode_ai_session" 且 domain == "monkeycode-ai.com"
///   且 expires > now 的条目；host_only，拼 Cookie 头只需 name=value。
///   每次现读、只读、不落缓存、不写日志、不打印 token（等同账号口令）。
///
/// 硬约束：
///  1) balance 是毫积分（1 积分 = 1000）；remaining = balance/1000，display = ceil（与官方 UI 一致）。
///  2) 余额只认 data.balance；钱包流水不闭合（实测差 472 积分），绝不反推/修正余额。
///  3) 标记 kind 方向未知时不要当收入；本模块不依赖流水取数值。
///  4) 只读：绝不调用 checkin(POST)/exchange/recharge/subscription(POST)/logout 等写接口。
///  5) HTTP 401 是纯文本 "Unauthorized"，按 JSON 解析会得到空对象——必须先看状态码。
///  6) 精确域名匹配，禁止 LIKE '%monkeycode%'（会混 .net/.online 同名 Cookie）。
///  7) code != 0 / 字段缺失 / 类型不符 / 非 JSON 一律判「未知」，绝不静默当 0。
@interface QIMonkeyCodeWeb : NSObject

/// 同步取数，必须在后台队列调用（QIStore 的 _queue）。
/// 成功返回：
///   remaining（积分，balance/1000，double）/ display（ceil，NSUInteger）/ balanceRaw（原毫积分）
///   dailyTokenBalance / dailyTokenLimit / plan / autoRenew / checkedIn
///   userId（账号指纹，可能脱敏前 8 位用于显示）/ userName
/// 失败返回 nil 并填充 error（凭据缺失/过期、401、业务错误、字段缺失、非 JSON、网络失败等）。
+ (nullable NSDictionary *)fetchCredits:(NSError **)error;

/// 不联网的本机会话状态描述，供设置/自检显示（不含任何令牌内容）。
+ (NSString *)sessionStatusText;

@end

NS_ASSUME_NONNULL_END
