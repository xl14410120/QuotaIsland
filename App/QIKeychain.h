#import "QICommon.h"

NS_ASSUME_NONNULL_BEGIN

/// 手动令牌通道：用户粘贴的令牌只存本机登录钥匙串，不写文件、不上传。
/// 槽位名与技术方案的三列表格一致（QI_CURSOR_TOKEN / QI_QODER_PAT / QI_WB_TOKEN / QI_WB_INTL_TOKEN）。
@interface QIKeychain : NSObject
+ (nullable NSString *)manualTokenForSlot:(NSString *)slot;
+ (BOOL)setManualToken:(NSString *)token forSlot:(NSString *)slot error:(NSError **)error;
+ (BOOL)hasManualTokenForSlot:(NSString *)slot;
@end

NS_ASSUME_NONNULL_END
