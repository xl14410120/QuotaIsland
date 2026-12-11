#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// v1.8.0：App 内一键续期窗口。WKWebView 执行真实阿里云 SSO 登录 JS
/// （havana 登录含 AWSC 设备指纹 / 风控滑块，纯 HTTP 回放不可靠）。
/// 不存储任何密码：用户在窗口内自行输入（或完成滑块/短信）；登录成功导航回
/// qoder 域时自动收割 qoder_session_cookie 写入自缓存，关窗回调。
/// Cookie store 用 nonPersistent，关窗即零凭据残留。
@interface QIQoderSSO : NSObject

/// 浏览器续期入口。App 读 Chrome Default profile 的 Cookie，因此必须开这个地址。
+ (NSURL *)reloginURL;

/// 打开续期窗口（SSO 登录页）。ok=YES 表示已收割到新会话并写入自缓存。
+ (void)beginReloginWithCompletion:(void (^)(BOOL ok, NSString *message))completion;

/// 自检钩子：注入既有会话 Cookie 直走 usage 页，验证「收割 → 写自缓存」
/// 管线（不进行真实登录，不输入任何凭据）。
+ (void)probeHarvestWithSessionValue:(NSString *)value
                          completion:(void (^)(BOOL ok))completion;

@end

NS_ASSUME_NONNULL_END