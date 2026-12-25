#import <AVFAudio/AVFAudio.h>

NS_ASSUME_NONNULL_BEGIN

/// AVAudioEngine raises Objective-C exceptions for states a route change can cause at any moment: no input, or a
/// format that is no longer the hardware's. Swift cannot catch one, and it would end an app that listens for hours.
/// These calls catch it here, with no Swift frame in between, and hand it on as an error.
@interface AudioEngineGuard : NSObject

/// Taps the input in the hardware's own format, prepares and starts. Touches the input node only: never the mixer or
/// the output node. When it fails, the engine is stopped and has no tap.
+ (nullable AVAudioFormat *)startInputOf:(AVAudioEngine *)engine
                              tapSeconds:(double)seconds
                                   block:(AVAudioNodeTapBlock)block
                                   error:(NSError **)error NS_SWIFT_NAME(startInput(of:tapSeconds:block:));

/// Removes the tap and stops.
+ (void)stopInputOf:(AVAudioEngine *)engine NS_SWIFT_NAME(stopInput(of:));

- (instancetype)init NS_UNAVAILABLE;

@end

/// Our own findings. The codes are four letters, like Core Audio's: 'noin' for a route without an input, 'excp' for an
/// exception.
FOUNDATION_EXPORT NSErrorDomain const AudioEngineGuardErrorDomain;

NS_ASSUME_NONNULL_END
