#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// インスタンスを保持している間だけ有効な、Mac 側の追加ディスプレイ。
@interface PBPhoneDisplay : NSObject
@property(nonatomic, readonly) CGDirectDisplayID displayID;
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height scale:(uint32_t)scale;
- (BOOL)updateWidth:(uint32_t)width height:(uint32_t)height scale:(uint32_t)scale;
@end

NS_ASSUME_NONNULL_END
