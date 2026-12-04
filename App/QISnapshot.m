#import "QISnapshot.h"

static NSInteger const QISnapshotVersion = 2;
static NSTimeInterval const QISnapshotMaxAge = 7 * 24 * 3600;  // 7 天后提示过期

@implementation QISnapshot

+ (NSString *)path {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:
                     @"Library/Application Support/QuotaIsland"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:NULL];
    return [dir stringByAppendingPathComponent:@"snapshot.json"];
}

+ (void)saveProviders:(NSArray<QIProvider *> *)providers {
    NSDictionary *existing = [self load] ?: @{};
    NSDictionary *old = existing[@"providers"];
    NSMutableDictionary *items = [NSMutableDictionary dictionary];
    if ([old isKindOfClass:NSDictionary.class]) [items addEntriesFromDictionary:old];
    NSTimeInterval now = [NSDate.date timeIntervalSince1970];

    for (QIProvider *p in providers) {
        // 只更新「本次实时成功」的来源；缓存 / 待同步 / 不可用一律保留原条目，
        // 时间戳不续命，用户能看出这份数据到底有多旧。
        if (p.state != QIStateOK && p.state != QIStateWarning && p.state != QIStateCritical) continue;
        if (!p.value.length) continue;
        NSMutableArray *dims = [NSMutableArray array];
        for (NSArray *pair in p.dims) {
            if ([pair isKindOfClass:NSArray.class] && pair.count >= 2)
                [dims addObject:@[pair[0] ?: @"—", pair[1] ?: @"—"]];
        }
        items[p.identifier] = @{
            @"savedAt": @(now),
            @"value": p.value,
            @"unit": p.unit ?: @"",
            @"plan": p.plan ?: @"",
            @"caption": p.caption ?: @"",
            @"remainPercent": @(p.remainPercent),
            @"dims": dims,
        };
    }
    NSDictionary *root = @{@"version": @(QISnapshotVersion),
                           @"savedAt": @(now),
                           @"providers": items};
    NSData *data = [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
    if (data.length) [data writeToFile:[self path] atomically:YES];
}

+ (NSDictionary *)load {
    NSData *data = [NSData dataWithContentsOfFile:[self path]];
    if (!data.length) return nil;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![root isKindOfClass:NSDictionary.class]) return nil;
    NSInteger v = [root[@"version"] integerValue];
    if (v != 1 && v != 2) return nil;   // v1 兼容读取，写入统一升级为 v2
    if (![root[@"providers"] isKindOfClass:NSDictionary.class]) return nil;
    return root;
}

+ (NSDate *)savedAtForRoot:(NSDictionary *)root {
    double ts = [root[@"savedAt"] doubleValue];
    return ts > 0 ? [NSDate dateWithTimeIntervalSince1970:ts] : nil;
}

+ (NSDate *)savedAtForRoot:(NSDictionary *)root identifier:(NSString *)identifier {
    NSDictionary *e = root[@"providers"][identifier];
    if (![e isKindOfClass:NSDictionary.class]) return nil;
    double ts = [e[@"savedAt"] doubleValue];
    if (ts > 0) return [NSDate dateWithTimeIntervalSince1970:ts];
    return [self savedAtForRoot:root];   // v1：整包共用一个时间
}

+ (BOOL)applyRoot:(NSDictionary *)root toProvider:(QIProvider *)p reason:(NSString *)reason {
    NSDictionary *e = root[@"providers"][p.identifier];
    if (![e isKindOfClass:NSDictionary.class]) return NO;
    NSString *value = e[@"value"];
    if (![value isKindOfClass:NSString.class] || !value.length) return NO;

    NSDate *at = [self savedAtForRoot:root identifier:p.identifier];
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"MM-dd HH:mm";
    NSString *when = at ? [f stringFromDate:at] : @"未知时间";
    BOOL stale = at && [[NSDate date] timeIntervalSinceDate:at] > QISnapshotMaxAge;

    p.value = value;
    p.unit = [e[@"unit"] isKindOfClass:NSString.class] ? e[@"unit"] : @"";
    p.plan = [e[@"plan"] isKindOfClass:NSString.class] ? e[@"plan"] : p.plan;
    p.caption = [e[@"caption"] isKindOfClass:NSString.class] ? e[@"caption"] : p.caption;
    p.remainPercent = [e[@"remainPercent"] doubleValue];
    NSArray *dims = e[@"dims"];
    if ([dims isKindOfClass:NSArray.class] && dims.count) p.dims = dims;
    p.state = QIStateCached;
    p.note = stale ? [NSString stringWithFormat:@"%@ · 快照 %@（已过期）", reason, when]
                   : [NSString stringWithFormat:@"%@ · 快照 %@", reason, when];
    return YES;
}

@end
