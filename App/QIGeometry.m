#import "QIGeometry.h"

@implementation QIGeometry

+ (BOOL)screenHasNotch:(NSScreen *)screen {
    return screen.safeAreaInsets.top > 0;
}

+ (CGFloat)notchWidthForScreen:(NSScreen *)screen {
    if (![self screenHasNotch:screen]) return 0;
    NSRect left = screen.auxiliaryTopLeftArea;
    NSRect right = screen.auxiliaryTopRightArea;
    if (NSIsEmptyRect(left) || NSIsEmptyRect(right)) return 0;
    CGFloat w = NSMinX(right) - NSMaxX(left);
    return w > 0 ? w : 0;
}

+ (NSRect)panelFrameForScreen:(NSScreen *)screen width:(CGFloat)width height:(CGFloat)height {
    NSRect f = screen.frame;
    CGFloat top = NSMaxY(f) - screen.safeAreaInsets.top;  // 刘海底边
    return NSMakeRect(NSMidX(f) - width / 2.0, top - height, width, height);
}

+ (NSRect)hoverFrameForScreen:(NSScreen *)screen {
    NSRect f = screen.frame;
    CGFloat notch = [self notchWidthForScreen:screen];
    if (notch <= 0) notch = 200;
    CGFloat h = MAX(28.0, screen.safeAreaInsets.top + 6.0);
    CGFloat w = notch + 40.0;
    return NSMakeRect(NSMidX(f) - w / 2.0, NSMaxY(f) - h, w, h);
}

@end
