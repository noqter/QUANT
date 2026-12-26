#import "MicEngineGuard.h"

// No AVAudioEngine or hardware nodes are constructed.
@interface StartStub : NSObject
@property int mode;
@end

@implementation StartStub
- (BOOL)startAndReturnError:(NSError **)error {
    if (_mode == 1) [NSException raise:NSInternalInconsistencyException format:@"test exception"];
    if (_mode == 2) *error = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
    return _mode == 0;
}
@end

int main(void) {
    @autoreleasepool {
        StartStub *stub = [StartStub new];
        for (int i = 0; i <= 4; ++i) {
            stub.mode = i % 4;
            NSError *error = nil;
            BOOL started = [MicEngineGuard startEngine:(AVAudioEngine *)stub error:&error];
            if (started != (stub.mode == 0)) return 1;
            if (started && error) return 2;
            if (!started && !error) return 3;
            if (stub.mode == 2 && (![error.domain isEqual:@"test"] || error.code != 42)) return 4;
            if ([error.localizedDescription containsString:@"test exception"]) return 5;
        }
    }
    puts("PASS audio start exception, NSError, missing error and subsequent start");
    return 0;
}
