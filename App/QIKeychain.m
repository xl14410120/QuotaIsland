#import "QIKeychain.h"
#import <Security/Security.h>
#import <Security/SecKeychain.h>
#import <Foundation/Foundation.h>

static NSString *const kService = @"QuotaIsland Manual Token";

/// v1.4：ad-hoc 签名每次编译都会变，旧钥匙串条目的 ACL 不再匹配新签名，
/// 静默查询会触发 SecurityAgent 授权弹窗并阻塞整个刷新队列。
/// 用一个「是否配置过」的偏好标记做短路：默认没配置任何手动令牌时，
/// 一次钥匙串都不碰；只有用户真的保存过才去读。
static NSString *QISlotFlagKey(NSString *slot) {
    return [@"QI.keychainHas." stringByAppendingString:slot];
}

@implementation QIKeychain

+ (nullable NSString *)manualTokenForSlot:(NSString *)slot {
    if (![NSUserDefaults.standardUserDefaults boolForKey:QISlotFlagKey(slot)]) return nil;
    NSDictionary *q = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kService,
        (__bridge id)kSecAttrAccount: slot,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
    };
    CFTypeRef r = NULL;
    // v1.5.2：ad-hoc 重签后旧 ACL 可能失配。读取时临时禁止钥匙串 UI，
    // 宁可返回 nil（该列显示「数据不可用」），也绝不弹 SecurityAgent 卡住刷新队列。
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    SecKeychainSetUserInteractionAllowed(false);
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &r);
    SecKeychainSetUserInteractionAllowed(true);
#pragma clang diagnostic pop
    if (st != errSecSuccess || !r) {
        if (r) CFRelease(r);
        return nil;
    }
    NSData *d = CFBridgingRelease(r);
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    return s.length ? s : nil;
}

+ (BOOL)setManualToken:(NSString *)token forSlot:(NSString *)slot error:(NSError **)error {
    NSData *data = [token dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *base = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kService,
        (__bridge id)kSecAttrAccount: slot
    };
    if (!token.length) {
        OSStatus st = SecItemDelete((__bridge CFDictionaryRef)base);
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:QISlotFlagKey(slot)];
        return st == errSecSuccess || st == errSecItemNotFound;
    }
    NSDictionary *attrs = @{(__bridge id)kSecValueData: data,
                            (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly};
    OSStatus st = SecItemAdd((__bridge CFDictionaryRef)([self merge:base with:attrs]), NULL);
    if (st == errSecDuplicateItem) {
        st = SecItemUpdate((__bridge CFDictionaryRef)base, (__bridge CFDictionaryRef)attrs);
    }
    if (st == errSecSuccess) {
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:QISlotFlagKey(slot)];
    } else if (error) {
        *error = [NSError errorWithDomain:@"QIKeychain" code:st
                                 userInfo:@{NSLocalizedDescriptionKey:
                                            [NSString stringWithFormat:@"钥匙串写入失败（%d）", (int)st]}];
    }
    return st == errSecSuccess;
}

+ (NSDictionary *)merge:(NSDictionary *)a with:(NSDictionary *)b {
    NSMutableDictionary *m = [a mutableCopy];
    [m addEntriesFromDictionary:b];
    return m;
}

+ (BOOL)hasManualTokenForSlot:(NSString *)slot {
    return [self manualTokenForSlot:slot].length > 0;
}

@end
