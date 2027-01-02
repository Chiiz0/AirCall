#import <WebRTC/RTCAudioDevice.h>

NS_ASSUME_NONNULL_BEGIN
typedef struct {
    uint32_t micSamples, padding, inputDiscard, inputGap, outputGap;
    uint32_t compressed, speakerDiscard, starved, queuePeak, tickGap;
    uint32_t errors, restarts;
    int32_t lastStatus;
} CBVoiceWindow;

/// Audio transport only. CallKit / LiveCommunicationKit own the audio session.
@interface CBVoiceDevice : NSObject <RTCAudioDevice>
@property(nonatomic) BOOL systemActive;
@property(nonatomic) BOOL interrupted;
@property(nonatomic) BOOL inCall;
@property(nonatomic) BOOL muted;
@property(nonatomic) BOOL held;
@property(nonatomic, readonly) BOOL recentSpeech;
- (void)resetHardware;
- (CBVoiceWindow)takeWindow;
@end
NS_ASSUME_NONNULL_END
