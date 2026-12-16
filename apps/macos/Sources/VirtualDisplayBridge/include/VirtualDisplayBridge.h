#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NSObject * _Nullable SRACreateVirtualDisplay(CGDirectDisplayID * _Nonnull displayID) NS_RETURNS_RETAINED;
NSObject * _Nullable SRACreateVirtualDisplayWithSize(
    CGDirectDisplayID * _Nonnull displayID,
    uint32_t logicalWidth,
    uint32_t logicalHeight,
    uint32_t hiDPI
) NS_RETURNS_RETAINED;
BOOL SRAUpdateVirtualDisplaySize(
    NSObject * _Nonnull display,
    uint32_t logicalWidth,
    uint32_t logicalHeight,
    uint32_t hiDPI
);
