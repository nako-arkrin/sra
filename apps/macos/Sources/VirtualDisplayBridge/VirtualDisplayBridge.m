#import "VirtualDisplayBridge.h"

@protocol SRADisplayDescriptor
- (void)setName:(NSString *)name;
- (void)setVendorID:(unsigned int)vendorID;
- (void)setProductID:(unsigned int)productID;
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
@end

@protocol SRADisplay
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
- (CGDirectDisplayID)displayID;
@end

NSObject *SRACreateVirtualDisplay(CGDirectDisplayID *displayID) {
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    if (![displayClass instancesRespondToSelector:@selector(initWithDescriptor:)] ||
        ![displayClass instancesRespondToSelector:@selector(applySettings:)] ||
        ![displayClass instancesRespondToSelector:@selector(displayID)] ||
        ![modeClass instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)] ||
        ![settingsClass instancesRespondToSelector:@selector(setModes:)]) return nil;
    for (NSString *selector in @[@"setName:", @"setVendorID:", @"setProductID:", @"setSerialNumber:",
                                 @"setQueue:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:", @"setSizeInMillimeters:",
                                 @"setWhitePoint:", @"setRedPrimary:", @"setGreenPrimary:", @"setBluePrimary:"]) {
        if (![descriptorClass instancesRespondToSelector:NSSelectorFromString(selector)]) return nil;
    }

    const unsigned int width = 1920, height = 1080;
    id<SRADisplayDescriptor> descriptor = [[descriptorClass alloc] init];
    [descriptor setName:@"SRA Virtual Display"];
    [descriptor setVendorID:0x5352];
    [descriptor setProductID:0x41];
    [descriptor setSerialNumber:1];
    [descriptor setQueue:dispatch_get_main_queue()];
    [descriptor setMaxPixelsWide:width];
    [descriptor setMaxPixelsHigh:height];
    [descriptor setSizeInMillimeters:CGSizeMake(508, 286)];
    [descriptor setWhitePoint:CGPointMake(0.3127, 0.3290)];
    [descriptor setRedPrimary:CGPointMake(0.6400, 0.3300)];
    [descriptor setGreenPrimary:CGPointMake(0.3000, 0.6000)];
    [descriptor setBluePrimary:CGPointMake(0.1500, 0.0600)];

    NSObject<SRADisplay> *display = [[displayClass alloc] initWithDescriptor:descriptor];
    id<SRADisplayMode> mode = [[modeClass alloc] initWithWidth:width height:height refreshRate:60];
    id<SRADisplaySettings> settings = [[settingsClass alloc] init];
    if (mode) [settings setModes:@[mode]];
    BOOL ready = mode && settings && [display applySettings:settings];
    *displayID = ready ? display.displayID : kCGNullDirectDisplay;
#if !__has_feature(objc_arc)
    [(id)descriptor release];
    [(id)mode release];
    [(id)settings release];
    if (!*displayID) [display release];
#endif
    return *displayID ? display : nil;
}
