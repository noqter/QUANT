#import "MicEngineGuard.h"

@implementation MicEngineGuard
+ (BOOL)startEngine:(AVAudioEngine *)engine error:(NSError **)error {
    // Limit exception unwinding to Objective-C frames. Never call Swift through @try.
    NSError *failure = nil;
    @try {
        if ([engine startAndReturnError:&failure]) return YES;
    } @catch (NSException *exception) {
        failure = nil;
    }
    if (error) {
        *error = failure ?: [NSError errorWithDomain:@"org.quant-community.mac.audio" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"Could not start audio. Check the input and output in System Settings → Sound and try again."}];
    }
    return NO;
}
@end
