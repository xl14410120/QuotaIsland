#import "QICommon.h"

NS_ASSUME_NONNULL_BEGIN

@interface QIGeometry : NSObject
/// 刘海宽度：由 auxiliaryTopLeftArea / auxiliaryTopRightArea 反推，不硬编码。
/// Objective-C 里这两个属性返回 NSRect（不是可空对象），需用 NSIsEmptyRect 判空。
+ (CGFloat)notchWidthForScreen:(NSScreen *)screen;
+ (BOOL)screenHasNotch:(NSScreen *)screen;
/// 看板 frame：贴在刘海底边、水平居中；返回 AppKit 屏幕坐标（y 向上）。
+ (NSRect)panelFrameForScreen:(NSScreen *)screen width:(CGFloat)width height:(CGFloat)height;
/// 刘海 hover 感应区：只覆盖顶部一小块，不遮挡菜单栏右侧状态项。
+ (NSRect)hoverFrameForScreen:(NSScreen *)screen;
@end

NS_ASSUME_NONNULL_END
