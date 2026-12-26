#import <AVFAudio/AVFAudio.h>

NS_ASSUME_NONNULL_BEGIN
@interface MicEngineGuard : NSObject
+ (BOOL)startEngine:(AVAudioEngine *)engine error:(NSError **)error NS_SWIFT_NAME(start(_:));
@end
NS_ASSUME_NONNULL_END
