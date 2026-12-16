#import "VirtualDisplayBridge.h"

@protocol SRADisplayDescriptor
- (void)setName:(NSString *)name;
- (void)setVendorID:(unsigned int)vendorID;
- (void)setProductID:(unsigned int)productID;
- (void)setSerialNum:(unsigned int)serialNum;
- (void)setSerialNumber:(unsigned int)serialNumber;
- (void)setQueue:(dispatch_queue_t)queue;
- (void)setMaxPixelsWide:(unsigned int)width;
- (void)setMaxPixelsHigh:(unsigned int)height;
- (void)setSizeInMillimeters:(CGSize)size;
- (void)setWhitePoint:(CGPoint)point;
- (void)setRedPrimary:(CGPoint)point;
- (void)setGreenPrimary:(CGPoint)point;
- (void)setBluePrimary:(CGPoint)point;
@end

@protocol SRADisplayMode
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
@end

@protocol SRADisplaySettings
- (void)setModes:(NSArray *)modes;
- (void)setHiDPI:(unsigned int)hiDPI;
@end

@protocol SRADisplay
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
- (CGDirectDisplayID)displayID;
@end

NSObject *SRACreateVirtualDisplay(CGDirectDisplayID *displayID) {
    return SRACreateVirtualDisplayWithSize(displayID, 1920, 1200, 1);
}

BOOL SRAUpdateVirtualDisplaySize(NSObject *display, uint32_t logicalWidth, uint32_t logicalHeight, uint32_t hiDPI) {
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    if (!display ||
        ![display respondsToSelector:@selector(applySettings:)] ||
        ![modeClass instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)] ||
        ![settingsClass instancesRespondToSelector:@selector(setModes:)]) return NO;
    const unsigned int width = logicalWidth ? logicalWidth : 1920;
    const unsigned int height = logicalHeight ? logicalHeight : 1200;
    id<SRADisplayMode> mode = [[modeClass alloc] initWithWidth:width height:height refreshRate:60];
    id<SRADisplaySettings> settings = [[settingsClass alloc] init];
    if ([settingsClass instancesRespondToSelector:@selector(setHiDPI:)]) {
        [settings setHiDPI:hiDPI ? 1 : 0];
    }
    if (mode) [settings setModes:@[mode]];
    BOOL ready = mode && settings && [(NSObject<SRADisplay> *)display applySettings:settings];
#if !__has_feature(objc_arc)
    [(id)mode release];
    [(id)settings release];
#endif
    return ready;
}

NSObject *SRACreateVirtualDisplayWithSize(CGDirectDisplayID *displayID, uint32_t logicalWidth, uint32_t logicalHeight, uint32_t hiDPI) {
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    if (![displayClass instancesRespondToSelector:@selector(initWithDescriptor:)] ||
        ![displayClass instancesRespondToSelector:@selector(applySettings:)] ||
        ![displayClass instancesRespondToSelector:@selector(displayID)] ||
        ![modeClass instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)] ||
        ![settingsClass instancesRespondToSelector:@selector(setModes:)]) return nil;
    BOOL hasSerialNum = [descriptorClass instancesRespondToSelector:@selector(setSerialNum:)];
    BOOL hasSerialNumber = [descriptorClass instancesRespondToSelector:@selector(setSerialNumber:)];
    if (!hasSerialNum && !hasSerialNumber) return nil;
    for (NSString *selector in @[@"setName:", @"setVendorID:", @"setProductID:",
                                 @"setQueue:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:", @"setSizeInMillimeters:",
                                 @"setWhitePoint:", @"setRedPrimary:", @"setGreenPrimary:", @"setBluePrimary:"]) {
        if (![descriptorClass instancesRespondToSelector:NSSelectorFromString(selector)]) return nil;
    }

    const unsigned int width = logicalWidth ? logicalWidth : 1920;
    const unsigned int height = logicalHeight ? logicalHeight : 1200;
    const unsigned int maxPixelsWide = 4096, maxPixelsHigh = 2400;
    id<SRADisplayDescriptor> descriptor = [[descriptorClass alloc] init];
    [descriptor setName:@"SRA Virtual Display"];
    [descriptor setVendorID:0x5352];
    [descriptor setProductID:0x41];
    if (hasSerialNum) {
        [descriptor setSerialNum:1];
    } else {
        [descriptor setSerialNumber:1];
    }
    dispatch_queue_t queue = dispatch_queue_create("io.github.nako-arkrin.sra.virtual-display", DISPATCH_QUEUE_SERIAL);
    [descriptor setQueue:queue];
    [descriptor setMaxPixelsWide:maxPixelsWide];
    [descriptor setMaxPixelsHigh:maxPixelsHigh];
    [descriptor setSizeInMillimeters:CGSizeMake(600, 375)];
    [descriptor setWhitePoint:CGPointMake(0.3127, 0.3290)];
    [descriptor setRedPrimary:CGPointMake(0.6400, 0.3300)];
    [descriptor setGreenPrimary:CGPointMake(0.3000, 0.6000)];
    [descriptor setBluePrimary:CGPointMake(0.1500, 0.0600)];

    NSObject<SRADisplay> *display = [[displayClass alloc] initWithDescriptor:descriptor];
    BOOL ready = display && SRAUpdateVirtualDisplaySize(display, width, height, hiDPI);
    *displayID = ready ? display.displayID : kCGNullDirectDisplay;
#if !__has_feature(objc_arc)
    dispatch_release(queue);
    [(id)descriptor release];
    if (!*displayID) [display release];
#endif
    return *displayID ? display : nil;
}
