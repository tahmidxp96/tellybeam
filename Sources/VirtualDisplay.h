#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

/// An extra 1920x1080 screen that exists as long as this object does.
/// Uses CoreGraphics' undocumented CGVirtualDisplay classes, so a macOS update could break it.
@interface VirtualDisplay : NSObject
@property(readonly) CGDirectDisplayID displayID;
- (nullable instancetype)initWithName:(nonnull NSString *)name;
@end
