#import "PhoneDisplayBridge.h"
#import <os/log.h>

// CGVirtualDisplay は非公開 API。型宣言はこのファイル内に閉じ、シンボルは
// 実行時に探す。未対応の macOS でも Host は起動でき、通常のミラーリングが働く。
@protocol PBDisplayDescriptor <NSObject>
@property(nonatomic, copy) NSString *name;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic) uint32_t vendorID, productID, serialNum, serialNumber;
@property(nonatomic) uint32_t maxPixelsWide, maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) CGPoint whitePoint, redPrimary, greenPrimary, bluePrimary;
@end

@protocol PBDisplaySettings <NSObject>
@property(nonatomic) uint32_t hiDPI;
@property(nonatomic, strong) NSArray *modes;
@end

@protocol PBDisplayMode <NSObject>
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)rate;
@end

@protocol PBDisplayDevice <NSObject>
- (instancetype)initWithDescriptor:(id<PBDisplayDescriptor>)descriptor;
- (BOOL)applySettings:(id<PBDisplaySettings>)settings;
@property(nonatomic, readonly) CGDirectDisplayID displayID;
@end

@implementation PBPhoneDisplay {
    id<PBDisplayDevice> _device;
}

- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height scale:(uint32_t)scale {
    self = [super init];
    if (!self) return nil;
    @try {
        Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class displayClass = NSClassFromString(@"CGVirtualDisplay");
        if (!descriptorClass || !displayClass) {
            os_log_error(OS_LOG_DEFAULT, "PadBridge: CGVirtualDisplay or its descriptor is unavailable");
            return nil;
        }
        id<PBDisplayDescriptor> descriptor = [descriptorClass new];
        descriptor.name = @"PadBridge iPhone";
        descriptor.queue = dispatch_get_main_queue();
        descriptor.vendorID = 0x5042;
        descriptor.productID = 1;
        // 仮想ディスプレイの解放直後に再接続すると、同じシリアル番号はまだ使用中のことがある。
        static uint32_t serial = 1;
        descriptor.serialNumber = serial;
        descriptor.serialNum = serial;
        // 保存される画面構成の数を制限しつつ、直近の番号との衝突を避ける。
        serial = (serial % 4) + 1;
        // 向きを変えても同じディスプレイを使う。設定できる最大値は両軸 2048 pt × 2。
        descriptor.maxPixelsWide = 4096;
        descriptor.maxPixelsHigh = 4096;
        descriptor.sizeInMillimeters = CGSizeMake(width * 25.4 / 110, height * 25.4 / 110);
        descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
        descriptor.redPrimary = CGPointMake(0.64, 0.33);
        descriptor.greenPrimary = CGPointMake(0.30, 0.60);
        descriptor.bluePrimary = CGPointMake(0.15, 0.06);
        _device = [(id<PBDisplayDevice>)[displayClass alloc] initWithDescriptor:descriptor];
        if (!_device || _device.displayID == kCGNullDirectDisplay) {
            os_log_error(OS_LOG_DEFAULT, "PadBridge: CGVirtualDisplay initialization returned no display");
            return nil;
        }
        _displayID = _device.displayID;
        if (![self updateWidth:width height:height scale:scale]) return nil;
        return self;
    } @catch (NSException *exception) {
        os_log_error(OS_LOG_DEFAULT, "PadBridge: creating CGVirtualDisplay raised %{public}@: %{private}@", exception.name, exception.reason);
        return nil;
    }
}

- (BOOL)updateWidth:(uint32_t)width height:(uint32_t)height scale:(uint32_t)scale {
    @try {
        Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
        Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
        if (!modeClass || !settingsClass) {
            os_log_error(OS_LOG_DEFAULT, "PadBridge: CGVirtualDisplayMode or settings are unavailable");
            return NO;
        }
        id mode = [(id<PBDisplayMode>)[modeClass alloc] initWithWidth:width height:height refreshRate:60];
        if (!mode) {
            os_log_error(OS_LOG_DEFAULT, "PadBridge: CGVirtualDisplayMode rejected %ux%u", width, height);
            return NO;
        }
        id<PBDisplaySettings> settings = [settingsClass new];
        settings.hiDPI = scale == 2;
        settings.modes = @[mode];
        if ([_device applySettings:settings]) return YES;
        os_log_error(OS_LOG_DEFAULT, "PadBridge: CGVirtualDisplay rejected %ux%u @%ux", width, height, scale);
        return NO;
    } @catch (NSException *exception) {
        os_log_error(OS_LOG_DEFAULT, "PadBridge: configuring CGVirtualDisplay raised %{public}@: %{private}@", exception.name, exception.reason);
        return NO;
    }
}
@end
