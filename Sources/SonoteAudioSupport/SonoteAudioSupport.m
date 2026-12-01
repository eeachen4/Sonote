#import "SonoteAudioSupport.h"

BOOL SonoteInstallMicrophoneTap(AVAudioNode *node, AVAudioNodeTapBlock block) {
    // A device can disappear between the hardware format check and installation.
    // On macOS 15/26 AVFAudio raises an Objective-C exception that Swift cannot catch.
    @try {
        [node installTapOnBus:0 bufferSize:2048 format:nil block:block];
        return YES;
    } @catch (NSException *exception) {
        NSLog(@"Sonote microphone tap installation failed: %@", exception.reason);
        return NO;
    }
}
