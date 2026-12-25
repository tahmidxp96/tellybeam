#import "VirtualDisplay.h"

@protocol VDDescriptor
@property(retain) dispatch_queue_t queue;
@property(retain) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, productID, vendorID, serialNum;
@property CGSize sizeInMillimeters;
@end
@protocol VDSettings
@property(retain) NSArray *modes;
@property unsigned int hiDPI;
@end
@interface NSObject (VDPrivate)
- (instancetype)initWithDescriptor:(id)d;
- (BOOL)applySettings:(id)s;
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)r;
- (unsigned int)displayID;
@end

@implementation VirtualDisplay {
    id _display;
}

- (instancetype)initWithName:(NSString *)name {
    if (!(self = [super init])) return nil;
    Class dc = NSClassFromString(@"CGVirtualDisplayDescriptor"), sc = NSClassFromString(@"CGVirtualDisplaySettings"),
          mc = NSClassFromString(@"CGVirtualDisplayMode"), vc = NSClassFromString(@"CGVirtualDisplay");
    if (!dc || !sc || !mc || !vc) return nil;
    @try {
        id<VDDescriptor> d = [dc new];
        d.queue = dispatch_get_main_queue();
        d.name = name;
        d.maxPixelsWide = 1920;     // drawn 1:1 with the stream: sharper text and a quarter of the drawing work
        d.maxPixelsHigh = 1080;
        d.sizeInMillimeters = CGSizeMake(1210, 680);
        d.vendorID = 0x434D;
        d.productID = 0x4354;
        d.serialNum = 11;
        _display = [[vc alloc] initWithDescriptor:d];
        id<VDSettings> s = [sc new];
        s.hiDPI = 1;    // without this macOS accepts the display but never brings it online
        s.modes = @[[[mc alloc] initWithWidth:1920 height:1080 refreshRate:60]];
        if (!_display || ![_display applySettings:s]) return nil;
        _displayID = [_display displayID];
    } @catch (NSException *e) {
        return nil;
    }
    return self;
}
@end
