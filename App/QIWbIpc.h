#import "QICommon.h"

NS_ASSUME_NONNULL_BEGIN

/// WorkBuddy 国内版 / WorkBuddy AI 国际版的只读客户端。
/// - 主通道：本地 IPC 的 wb.request 代发（客户端自动注入登录态，不接触 token）。
/// - 备通道：用户手动粘贴的 Bearer Token + User-Id 直连内部只读接口，
///   用于客户端未运行时仍能取到实时数值。令牌只存本机钥匙串，不落盘到快照。
/// 全程无 OCR。endpoint / ticket / token 只在进程内存中使用，绝不打印或落盘。
@interface QIWbIpc : NSObject

/// 读取 /billing/meter/get-user-resource-summary，返回响应体 JSON（失败返回 nil）。
+ (nullable NSDictionary *)fetchSummaryForEndpointFile:(NSString *)path
                                                 error:(NSError **)error;

/// 通用只读请求：path 必须以 / 开头，body 为 JSON 对象。
+ (nullable NSDictionary *)fetchPath:(NSString *)path
                       endpointFile:(NSString *)endpointFile
                               body:(NSDictionary *)body
                              error:(NSError **)error;

/// 客户端未运行时的直连通道。host 形如 https://www.workbuddy.ai（不带尾斜杠）。
+ (nullable NSDictionary *)fetchSummaryDirectToHost:(NSString *)host
                                              token:(NSString *)token
                                                uid:(NSString *)uid
                                              error:(NSError **)error;

+ (nullable NSDictionary *)fetchPathDirect:(NSString *)path
                                      host:(NSString *)host
                                     token:(NSString *)token
                                       uid:(NSString *)uid
                                      body:(NSDictionary *)body
                                     error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
