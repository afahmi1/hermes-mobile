#import "AudioEngineGuard.h"

NSErrorDomain const AudioEngineGuardErrorDomain = @"AudioEngineGuard";

@implementation AudioEngineGuard

+ (nullable AVAudioFormat *)startInputOf:(AVAudioEngine *)engine
                              tapSeconds:(double)seconds
                                   block:(AVAudioNodeTapBlock)block
                                   error:(NSError **)error {
    NSError *problem = nil;
    @try {
        AVAudioInputNode *input = engine.inputNode;
        AVAudioFormat *format = [input outputFormatForBus:0];
        if (format.sampleRate > 0 && format.channelCount > 0) {
            // The tap's own size. It does not change the hardware buffer.
            AVAudioFrameCount frames = (AVAudioFrameCount)(format.sampleRate * seconds);
            BOOL tapped = YES;
            if (@available(iOS 27.0, macOS 27.0, *)) {
                tapped = [input installTapOnBus:0 bufferSize:frames format:format error:&problem block:block];
            } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                [input installTapOnBus:0 bufferSize:frames format:format block:block];
#pragma clang diagnostic pop
            }
            if (tapped) {
                [engine prepare];
                if ([engine startAndReturnError:&problem]) return format;
            }
        } else {
            problem = [NSError errorWithDomain:AudioEngineGuardErrorDomain code:'noin' userInfo:nil];
        }
    } @catch (NSException *exception) {
#if DEBUG
        NSLog(@"AudioEngineGuard caught %@: %@", exception.name, exception.reason);
#endif
        problem = nil;
    }
    [self stopInputOf:engine];
    if (error) *error = problem ?: [NSError errorWithDomain:AudioEngineGuardErrorDomain code:'excp' userInfo:nil];
    return nil;
}

+ (void)stopInputOf:(AVAudioEngine *)engine {
    @try {
        [engine.inputNode removeTapOnBus:0];
        [engine stop];
    } @catch (NSException *exception) {
        // It has no input to stop.
    }
}

@end
