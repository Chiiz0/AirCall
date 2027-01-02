#import "CBVoiceDevice.h"
#import <AudioToolbox/AudioToolbox.h>
#import <mach/mach_time.h>
#import <pthread.h>
#include <chrono>
#include <mutex>
#include <thread>
#include "AudioTimeline.hpp"

namespace {
using namespace aircall;
using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;
uint32_t nowMs() {
    return (uint32_t)std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now().time_since_epoch()).count();
}
enum : uint32_t { Active=1, Session=2, Interrupted=4, Playing=8, Recording=16, Muted=32, Held=64 };
bool permitted(uint32_t flags) {
    return (flags & (Active|Session|Interrupted|Held)) == (Active|Session) && (flags & (Playing|Recording));
}
AudioBufferList mono(int16_t *pcm, UInt32 frames) {
    return {1, {{1, UInt32(frames*sizeof(int16_t)), pcm}}};
}

// The hardware callbacks have no locks, ARC traffic, allocation, or WebRTC
// calls. The media thread owns unit creation, disposal and the ADM delegate.
struct VoiceIO {
    AudioComponentInstance unit = nullptr;
    AudioTimeline line;
    std::atomic<uint32_t> flags{0}, revision{0}, errors{0}, restarts{0};
    std::atomic<int32_t> lastStatus{0};
    std::atomic<bool> done{false};
    std::atomic<bool> resetCapture{false};
    std::mutex delivery;
    std::thread thread;
    dispatch_semaphore_t wake = dispatch_semaphore_create(0);
    int16_t input[8192]{};

    void failure(OSStatus status) { lastStatus = status; ++errors; }

    static OSStatus record(void *ctx, AudioUnitRenderActionFlags *actions,
                           const AudioTimeStamp *time, UInt32 bus, UInt32 n, AudioBufferList *) {
        auto &io = *static_cast<VoiceIO *>(ctx);
        if (!n) return noErr;
        if (n > 8192) { io.failure(kAudioUnitErr_TooManyFramesToProcess); return kAudioUnitErr_TooManyFramesToProcess; }
        auto list = mono(io.input, n);
        OSStatus result = AudioUnitRender(io.unit, actions, time, bus, n, &list);
        if (result) { io.failure(result); return result; }
        auto f = io.flags.load();
        if (permitted(f) && (f & (Recording|Muted)) == Recording)
            io.line.putMic(io.input,n,nowMs());
        else
            io.line.idleMic(nowMs());
        return noErr;
    }
    static OSStatus render(void *ctx, AudioUnitRenderActionFlags *actions,
                           const AudioTimeStamp *, UInt32, UInt32 n, AudioBufferList *list) {
        auto &io = *static_cast<VoiceIO *>(ctx);
        auto f = io.flags.load();
        if (!list || !list->mNumberBuffers || !list->mBuffers[0].mData) return kAudio_ParamError;
        if (!permitted(f) || !(f & Playing) || list->mNumberBuffers!=1 ||
            n > list->mBuffers[0].mDataByteSize / sizeof(int16_t)) {
            for (UInt32 i=0; i<list->mNumberBuffers; ++i) {
                auto &b=list->mBuffers[i];
                if (b.mData) memset(b.mData,0,b.mDataByteSize);
            }
            *actions |= kAudioUnitRenderAction_OutputIsSilence;
            io.line.idleSpeaker(nowMs());
        } else {
            io.line.play(static_cast<int16_t *>(list->mBuffers[0].mData),n,nowMs());
        }
        return noErr;
    }
    // Use Apple's voice processing unit for hardware AEC and route conversion.
    // 48 kHz is the client format, not an assumption about a Bluetooth device.
    OSStatus open() {
        AudioComponentDescription desc{kAudioUnitType_Output,kAudioUnitSubType_VoiceProcessingIO,
                                        kAudioUnitManufacturer_Apple,0,0};
        auto component = AudioComponentFindNext(nullptr,&desc);
        if (!component) return kAudio_ParamError;
        OSStatus err = AudioComponentInstanceNew(component,&unit);
        if (err) return err;
        auto set = [&](AudioUnitPropertyID key, AudioUnitScope scope, UInt32 bus, auto value) {
            if (!err) err=AudioUnitSetProperty(unit,key,scope,bus,&value,sizeof(value));
        };
        set(kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Input,1,UInt32(1));
        set(kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Output,0,UInt32(1));
        AudioStreamBasicDescription pcm{48000,kAudioFormatLinearPCM,
            kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked|kAudioFormatFlagsNativeEndian,
            2,1,2,1,16,0};
        set(kAudioUnitProperty_StreamFormat,kAudioUnitScope_Output,1,pcm);
        set(kAudioUnitProperty_StreamFormat,kAudioUnitScope_Input,0,pcm);
        set(kAudioOutputUnitProperty_SetInputCallback,kAudioUnitScope_Global,1,AURenderCallbackStruct{record,this});
        set(kAudioUnitProperty_SetRenderCallback,kAudioUnitScope_Input,0,AURenderCallbackStruct{render,this});
        if (!err) err=AudioUnitInitialize(unit);
        if (!err && permitted(flags)) err=AudioOutputUnitStart(unit);
        return err;
    }
    void close() {
        if (!unit) return;
        AudioOutputUnitStop(unit);
        AudioUnitUninitialize(unit);
        AudioComponentInstanceDispose(unit);
        unit = nullptr;
        line.reset();
    }
    void change(uint32_t bit, bool enable) {
        // A stop is a barrier for the delegate. Hardware shutdown itself stays
        // off the CallKit, signaling and WebRTC worker threads.
        std::lock_guard<std::mutex> lock(delivery);
        uint32_t old = flags, next = enable ? (old|bit) : (old & ~bit);
        if (next == old) return;
        flags = next;
        if (bit==Muted || bit==Recording) resetCapture=true;
        if ((permitted(old) && !permitted(next)) || (!enable && bit==Playing)) ++revision;
        dispatch_semaphore_signal(wake);
    }
    void pump(RTCAudioDeviceGetPlayoutDataBlock get, RTCAudioDeviceDeliverRecordedDataBlock put) {
        pthread_setname_np("AirCall audio clock");
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE,0);
        uint32_t current=0, started=0, last=0;
        double sampleTime=0;
        auto next=Clock::now();
        while (!done) {
            @autoreleasepool {
                auto f=flags.load();
                if (unit && (current!=revision || !permitted(f))) close();
                if (!permitted(f)) {
                    dispatch_semaphore_wait(wake,DISPATCH_TIME_FOREVER);
                    continue;
                }
                if (!unit) {
                    current=revision;
                    OSStatus status=open();
                    if (status) {
                        failure(status);
                        close();
                        dispatch_semaphore_wait(wake,dispatch_time(DISPATCH_TIME_NOW,250*NSEC_PER_MSEC));
                        continue;
                    }
                    started=nowMs(); last=0; next=Clock::now();
                }
                auto now=nowMs();
                if (line.stalled(now,started,(f&(Recording|Muted))==Recording,f&Playing)) {
                    ++restarts; close(); continue;
                }
                {
                    std::lock_guard<std::mutex> lock(delivery);
                    f=flags;
                    if (done || current!=revision || !permitted(f)) continue;
                    if (last) raise(line.tickGap,now-last);
                    last=now;
                    AudioTimeStamp time{};
                    time.mSampleTime=sampleTime;
                    time.mHostTime=mach_absolute_time();
                    time.mFlags=kAudioTimeStampSampleTimeValid|kAudioTimeStampHostTimeValid;
                    sampleTime += block;
                    int16_t pcm[block]{};
                    if (f & Playing) {
                        auto list=mono(pcm,block);
                        AudioUnitRenderActionFlags action=0;
                        OSStatus err=get(&action,&time,0,block,&list);
                        if (err) failure(err);
                        if (err || (action&kAudioUnitRenderAction_OutputIsSilence)) std::fill_n(pcm,block,0);
                        line.putSpeaker(pcm,now);
                    }
                    if (resetCapture.exchange(false)) line.flushMic();
                    if (f & Recording) {
                        if (f & Muted) std::fill_n(pcm,block,0);
                        else line.getMic(pcm);
                        auto list=mono(pcm,block);
                        AudioUnitRenderActionFlags action=0;
                        OSStatus err=put(&action,&time,1,block,&list,nullptr,nil);
                        if (err) failure(err);
                    }
                }
                next+=10ms;
                // Keep a stable cadence after mild jitter. Never deliver an
                // unbounded burst if the process itself was suspended.
                if (next+10ms<Clock::now()) next=Clock::now()+10ms;
                std::this_thread::sleep_until(next);
            }
        }
        close();
    }
};
}

@implementation CBVoiceDevice {
    VoiceIO _io;
    id<RTCAudioDeviceDelegate> _delegate;
}
- (BOOL)initializeWithDelegate:(id<RTCAudioDeviceDelegate>)delegate {
    if (_delegate) return _delegate==delegate;
    auto get = delegate.getPlayoutData;
    auto put = delegate.deliverRecordedData;
    if (!get || !put) return NO;
    _delegate = delegate;
    _io.done = false;
    VoiceIO *io = &_io;
    io->thread = std::thread([io,get,put]{io->pump(get,put);});
    return YES;
}
- (BOOL)terminateDevice {
    if (!_delegate) return YES;
    _io.done=true;
    _io.flags.fetch_and(~(Playing|Recording));
    dispatch_semaphore_signal(_io.wake);
    _io.thread.join();
    _delegate=nil;
    return YES;
}
- (void)dealloc { [self terminateDevice]; }
- (BOOL)isInitialized { return _delegate!=nil; }
- (double)deviceInputSampleRate { return 48000; }
- (double)deviceOutputSampleRate { return 48000; }
- (NSTimeInterval)inputIOBufferDuration { return 0.01; }
- (NSTimeInterval)outputIOBufferDuration { return 0.01; }
- (NSInteger)inputNumberOfChannels { return 1; }
- (NSInteger)outputNumberOfChannels { return 1; }
- (NSTimeInterval)inputLatency { return 0.02; }
- (NSTimeInterval)outputLatency { return 0.02; }
- (BOOL)isPlayoutInitialized { return self.isInitialized; }
- (BOOL)isRecordingInitialized { return self.isInitialized; }
- (BOOL)initializePlayout { return self.isInitialized; }
- (BOOL)initializeRecording { return self.isInitialized; }
- (BOOL)isPlaying { return (_io.flags & Playing)!=0; }
- (BOOL)isRecording { return (_io.flags & Recording)!=0; }
- (BOOL)startPlayout { _io.change(Playing,true); return YES; }
- (BOOL)startRecording { _io.change(Recording,true); return YES; }
- (BOOL)stopPlayout { _io.change(Playing,false); return YES; }
- (BOOL)stopRecording { _io.change(Recording,false); return YES; }
- (BOOL)systemActive { return (_io.flags & Active)!=0; }
- (void)setSystemActive:(BOOL)value { _io.change(Active,value); }
- (BOOL)interrupted { return (_io.flags & Interrupted)!=0; }
- (void)setInterrupted:(BOOL)value { _io.change(Interrupted,value); }
- (BOOL)inCall { return (_io.flags & Session)!=0; }
- (void)setInCall:(BOOL)value { _io.change(Session,value); }
- (BOOL)muted { return (_io.flags & Muted)!=0; }
- (void)setMuted:(BOOL)value { _io.change(Muted,value); }
- (BOOL)held { return (_io.flags & Held)!=0; }
- (void)setHeld:(BOOL)value { _io.change(Held,value); }
- (BOOL)recentSpeech { return _io.line.recentlySpeaking(nowMs()); }
- (void)resetHardware { ++_io.revision; dispatch_semaphore_signal(_io.wake); }
- (CBVoiceWindow)takeWindow {
    auto &l = _io.line;
    return {l.captured.exchange(0),l.padded.exchange(0),l.micDiscard.exchange(0),
        l.inputGap.exchange(0),l.outputGap.exchange(0),l.compressed.exchange(0),
        l.skipped.exchange(0),l.starved.exchange(0),l.peakDepth.exchange(0),l.tickGap.exchange(0),
        _io.errors.exchange(0),_io.restarts.exchange(0),_io.lastStatus.exchange(0)};
}
@end
