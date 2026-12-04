#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// v1.8.1：MiniMax 积分看板（严格只读）。
///
/// 取数通道来自《MiniMax 积分（Credits）取数技术文档》（2026-11-26 本机实测）：
///   POST /matrix/api/v1/user/get_user_extra_info   → 个人 workspace_id
///   POST /matrix/api/v1/commerce/get_membership_info → op_credit_summary（★积分余额）
///   GET  /minimax-cloud/api/v1/credit/details      → 逐笔到期（可选维度）
///   GET  /minimax-cloud/api/v1/signin/status       → 签到状态（可选维度）
///   GET  /v1/api/user/info                         → realUserID（进程内缓存）
/// 主域：https://agent.minimax.cn（国内 cn；国际走 agent.minimax.io，按 auth-state region）
///
/// 凭据：~/.minimax/auth/prod/<region>/mcode-public/auth.json 的 accessToken（明文），
///   每次现读不缓存；v1.8.11 起令牌到期时走标准 OAuth refresh_token 自动续期，
///   双轮转令牌以 0600 写回本机文件。绝不调用业务写接口 /api/user/renewal。
/// 签名：每个请求带 yy / x-timestamp / x-signature 三件套（见 .m 的 QIMWMakeHeaders）。
///
/// 硬约束：
///  1) 余额只认 op_credit_summary.total_remaining_amount；
///     total_remains_credit / opcredit_balance 对已迁移账号恒为 0，绝不能用。
///  2) 逐笔 remaining_amount 之和 ≠ 余额（两次采样间在消耗），明细只用于到期分析。
///  3) 业务只读：绝不调用 signin/claim（真实签到）、user/renewal 及任何业务写接口；
///     唯一例外是 v1.8.11 的标准 OAuth /oauth2/token 刷新（只轮换本机令牌）。
///  4) 业务错误藏在 HTTP 200 里（base_resp.status_code != 0），不能只看状态码。
///
/// 数值口径：total_remaining_amount == purchased_remaining_amount + free_remaining_amount
/// （容差 0.01），都是字符串、必须按浮点解析；不闭合即拒绝写入。
@interface QIMiniMaxWeb : NSObject

/// 同步取数，必须在后台队列调用（QIStore 的 _queue）。
/// 成功返回：
///   total / purchased / free / migrated / planType（积分余额与拆分）
///   nearestExpiry（NSDate 或 NSNull，最近一笔未过期积分到期日）/ soonCount / soonCredits（30 天内到期）
///   details（逐笔数组，每笔 @{date, grantedAt, remain, capacity, consumed, type, expired}）
///   todaySigned（BOOL）/ nextReward（下次签到可得积分）/ detailCount
/// 失败返回 nil 并填充 error（凭据缺失/过期、签名失败、业务错误、字段缺失、数值不闭合、网络失败等）。
+ (nullable NSDictionary *)fetchCredits:(NSError **)error;

/// 不联网的本机凭据状态描述，供设置/自检显示（不含任何令牌内容）。
+ (NSString *)sessionStatusText;

/// 纯函数：与 JS 一致的签名头三件套（供 QI_PROBE=minimax 断言，零副作用、不联网）。
/// now = 毫秒时间戳；sec 由 now/1000 推导。返回 @{@"yy":..,@"x-timestamp":..,@"x-signature":..}
+ (NSDictionary *)signHeadersForPath:(NSString *)path
                                  qs:(NSString *)qs
                                body:(NSString *)body
                                 now:(long long)now;

@end

NS_ASSUME_NONNULL_END
