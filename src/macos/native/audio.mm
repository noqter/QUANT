// Sound devices, app volumes and streams.
#import "common.h"
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
#include <algorithm>
#include <atomic>
#include <dlfcn.h>
#include <vector>

// Devices with this prefix are our own and stay out of every list.
static NSString *const kOwn = @"cz.breakthepattern.quant.audio.";

struct QmDevice {
    char uid[256];
    char name[256];
    bool input, output, standard_in, standard_out, standard_alert;
};
struct QmProcess {
    uint32_t object;
    int32_t pid;
    bool output, here;
};

// ---- Properties ----

static AudioObjectPropertyAddress address(AudioObjectPropertySelector selector,
                                          AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal,
                                          AudioObjectPropertyElement element = kAudioObjectPropertyElementMain) {
    return {selector, scope, element};
}
template <class T> static bool get(AudioObjectID object, AudioObjectPropertyAddress at, T *value) {
    UInt32 size = sizeof(T);
    return AudioObjectGetPropertyData(object, &at, 0, nullptr, &size, value) == noErr;
}
static std::vector<AudioObjectID> objects(AudioObjectID object, AudioObjectPropertyAddress at) {
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(object, &at, 0, nullptr, &size) != noErr) return {};
    std::vector<AudioObjectID> list(size / sizeof(AudioObjectID));
    if (AudioObjectGetPropertyData(object, &at, 0, nullptr, &size, list.data()) != noErr) return {};
    list.resize(size / sizeof(AudioObjectID));
    return list;
}
static NSString *string(AudioObjectID object, AudioObjectPropertySelector selector) {
    CFStringRef value = nullptr;
    if (!get(object, address(selector), &value) || !value) return @"";
    return CFBridgingRelease(value);
}
static AudioObjectPropertyScope scopeOf(bool input) {
    return input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
}
static bool hasStreams(AudioObjectID id, bool input) {
    return !objects(id, address(kAudioDevicePropertyStreams, scopeOf(input))).empty();
}
static AudioObjectID device(const char *uid) {
    @autoreleasepool {
        auto at = address(kAudioHardwarePropertyTranslateUIDToDevice);
        CFStringRef name = (__bridge CFStringRef)text(uid);
        AudioObjectID found = kAudioObjectUnknown;
        UInt32 size = sizeof(found);
        AudioObjectGetPropertyData(kAudioObjectSystemObject, &at, sizeof(name), &name, &size, &found);
        return found;
    }
}

extern "C" int qm_audio_devices(QmDevice *out, int cap) {
    AudioObjectID def_in = 0, def_out = 0, def_alert = 0;
    get(kAudioObjectSystemObject, address(kAudioHardwarePropertyDefaultInputDevice), &def_in);
    get(kAudioObjectSystemObject, address(kAudioHardwarePropertyDefaultOutputDevice), &def_out);
    get(kAudioObjectSystemObject, address(kAudioHardwarePropertyDefaultSystemOutputDevice), &def_alert);
    int n = 0;
    for (AudioObjectID id : objects(kAudioObjectSystemObject, address(kAudioHardwarePropertyDevices))) {
        @autoreleasepool {
            NSString *uid = string(id, kAudioDevicePropertyDeviceUID);
            UInt32 hidden = 0;
            get(id, address(kAudioDevicePropertyIsHidden), &hidden);
            if (n >= cap || !uid.length || hidden || [uid hasPrefix:kOwn]) continue;
            QmDevice &d = out[n];
            d.input = hasStreams(id, true);
            d.output = hasStreams(id, false);
            d.standard_in = id == def_in;
            d.standard_out = id == def_out;
            d.standard_alert = id == def_alert;
            fill(d.uid, sizeof(d.uid), uid);
            fill(d.name, sizeof(d.name), string(id, kAudioObjectPropertyName));
            if (d.input || d.output) n++;
        }
    }
    return n;
}

// Main element when the device has one, else the channels.
static std::vector<AudioObjectPropertyElement> elements(AudioObjectID id, AudioObjectPropertySelector selector,
                                                        bool input) {
    auto at = address(selector, scopeOf(input));
    if (AudioObjectHasProperty(id, &at)) return {kAudioObjectPropertyElementMain};
    std::vector<AudioObjectPropertyElement> list;
    for (AudioObjectPropertyElement e = 1; e <= 32; e++) {
        at.mElement = e;
        if (AudioObjectHasProperty(id, &at)) list.push_back(e);
    }
    return list;
}
template <class T>
static bool setAll(AudioObjectID id, AudioObjectPropertySelector selector, bool input, T value) {
    bool any = false;
    for (auto e : elements(id, selector, input)) {
        auto at = address(selector, scopeOf(input), e);
        Boolean can = false;
        if (AudioObjectIsPropertySettable(id, &at, &can) != noErr || !can) continue;
        if (AudioObjectSetPropertyData(id, &at, 0, nullptr, sizeof(T), &value) != noErr) return false;
        any = true;
    }
    return any;
}
template <class T>
static bool first(AudioObjectID id, AudioObjectPropertySelector selector, bool input, T *value) {
    auto list = elements(id, selector, input);
    return !list.empty() && get(id, address(selector, scopeOf(input), list[0]), value);
}
// 'vmvc', the volume macOS itself shows. It also covers devices with per channel controls.
static const AudioObjectPropertySelector kVirtualVolume = 'vmvc';

extern "C" bool qm_volume(const char *uid, bool input, float *value) {
    AudioObjectID id = device(uid);
    Float32 v = 0;
    if (!get(id, address(kVirtualVolume, scopeOf(input)), &v) &&
        !first(id, kAudioDevicePropertyVolumeScalar, input, &v))
        return false;
    *value = v;
    return true;
}
extern "C" bool qm_set_volume(const char *uid, bool input, float value) {
    AudioObjectID id = device(uid);
    Float32 v = std::clamp(value, 0.f, 1.f);
    auto at = address(kVirtualVolume, scopeOf(input));
    Boolean can = false;
    if (AudioObjectHasProperty(id, &at) && AudioObjectIsPropertySettable(id, &at, &can) == noErr && can)
        return AudioObjectSetPropertyData(id, &at, 0, nullptr, sizeof(v), &v) == noErr;
    return setAll(id, kAudioDevicePropertyVolumeScalar, input, v);
}
extern "C" int qm_mute(const char *uid, bool input) {
    UInt32 v = 0;
    return first(device(uid), kAudioDevicePropertyMute, input, &v) ? v != 0 : -1;
}
extern "C" bool qm_set_mute(const char *uid, bool input, bool on) {
    return setAll(device(uid), kAudioDevicePropertyMute, input, (UInt32)on);
}
extern "C" bool qm_db_range(const char *uid, bool input, float *min, float *max, float *db) {
    AudioObjectID id = device(uid);
    AudioValueRange range{};
    Float32 v = 0;
    if (!first(id, kAudioDevicePropertyVolumeRangeDecibels, input, &range) ||
        !first(id, kAudioDevicePropertyVolumeDecibels, input, &v))
        return false;
    *min = range.mMinimum;
    *max = range.mMaximum;
    *db = v;
    return true;
}
extern "C" bool qm_set_db(const char *uid, bool input, float db) {
    return setAll(device(uid), kAudioDevicePropertyVolumeDecibels, input, (Float32)db);
}
// kind 0: output, 1: input, 2: output of the alert sounds.
extern "C" bool qm_set_standard(const char *uid, int kind) {
    AudioObjectID id = device(uid);
    auto at = address(kind == 0   ? kAudioHardwarePropertyDefaultOutputDevice
                      : kind == 1 ? kAudioHardwarePropertyDefaultInputDevice
                                  : kAudioHardwarePropertyDefaultSystemOutputDevice);
    return id && AudioObjectSetPropertyData(kAudioObjectSystemObject, &at, 0, nullptr, sizeof(id), &id) == noErr;
}

// ---- Permission ----

// There is no public API for the System Audio Recording permission, and without it taps deliver silence.
// 1 allowed, 0 refused, -1 not decided yet.
extern "C" int qm_capture_allowed(bool ask) {
    static void *tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW);
    auto check = (int (*)(CFStringRef, CFDictionaryRef))(tcc ? dlsym(tcc, "TCCAccessPreflight") : nullptr);
    if (!check) return 1;
    int state = check(CFSTR("kTCCServiceAudioCapture"), nullptr);
    if (state == 0) return 1;
    if (state == 1) return 0;
    auto request = (void (*)(CFStringRef, CFDictionaryRef, void (^)(BOOL)))dlsym(tcc, "TCCAccessRequest");
    // Tests never ask, and one question at a time is enough.
    static std::atomic<bool> asked{false};
    if (ask && request && !getenv("QUANT_QUIET") && !asked.exchange(true)) request(CFSTR("kTCCServiceAudioCapture"), nullptr, ^(BOOL){});
    return -1;
}

// ---- Processes ----

extern "C" int qm_audio_processes(const char *uid, QmProcess *out, int cap) {
    AudioObjectID wanted = uid && *uid ? device(uid) : 0;
    int n = 0;
    for (AudioObjectID id : objects(kAudioObjectSystemObject, address(kAudioHardwarePropertyProcessObjectList))) {
        pid_t pid = 0;
        if (n >= cap || !get(id, address(kAudioProcessPropertyPID), &pid)) continue;
        UInt32 on = 0;
        get(id, address(kAudioProcessPropertyIsRunningOutput), &on);
        auto used = objects(id, address(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput));
        out[n++] = {id, pid, on != 0,
                    !wanted || used.empty() || std::find(used.begin(), used.end(), wanted) != used.end()};
    }
    return n;
}
// The app a helper process works for.
extern "C" int qm_responsible(int pid) {
    static auto find = (pid_t(*)(pid_t))dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid");
    pid_t app = find ? find(pid) : pid;
    return app > 0 ? app : pid;
}

// ---- Streams ----

// One writer and one reader of stereo frames, no locks.
struct Ring {
    static const size_t kSize = 1 << 17; // frames, more than half a second at 192 kHz
    std::vector<float> data = std::vector<float>(kSize * 2);
    std::atomic<size_t> head{0}, tail{0};
    size_t used() const { return head.load(std::memory_order_acquire) - tail.load(std::memory_order_acquire); }
    void push(float l, float r) {
        size_t h = head.load(std::memory_order_relaxed);
        if (h - tail.load(std::memory_order_acquire) >= kSize) return;
        data[(h % kSize) * 2] = l;
        data[(h % kSize) * 2 + 1] = r;
        head.store(h + 1, std::memory_order_release);
    }
    bool pop(float *l, float *r) {
        size_t t = tail.load(std::memory_order_relaxed);
        if (t == head.load(std::memory_order_acquire)) return false;
        *l = data[(t % kSize) * 2];
        *r = data[(t % kSize) * 2 + 1];
        tail.store(t + 1, std::memory_order_release);
        return true;
    }
};

enum Kind { kInput, kOutput, kCapture, kMeter, kGain };

struct Stream {
    Kind kind;
    AudioObjectID real = 0; // the hardware device, watched for removal
    AudioObjectID runs = 0; // where the IOProc is: the device or our aggregate
    AudioObjectID tap = 0;
    AudioDeviceIOProcID proc = nullptr;
    double rate = 48000; // of `runs`
    AudioConverterRef convert = nullptr;
    Ring ring;
    std::atomic<float> gain{1}, peak{0}, sent{0};
    std::vector<float> scratch = std::vector<float>(8192 * 2);
};

static float soft(float y) {
    float excess = fabsf(y) - 0.75f;
    return excess <= 0 ? y : copysignf(1 - 0.25f / (1 + 4 * excess), y);
}
static void note(std::atomic<float> &peak, float value) {
    float old = peak.load(std::memory_order_relaxed);
    while (value > old && !peak.compare_exchange_weak(old, value, std::memory_order_relaxed)) {}
}
static UInt32 frames(const AudioBuffer &b) {
    return b.mData && b.mNumberChannels ? b.mDataByteSize / (sizeof(float) * b.mNumberChannels) : 0;
}

// Audio thread: no allocation, no locks, no Objective-C.
static OSStatus process(AudioObjectID, const AudioTimeStamp *, const AudioBufferList *in, const AudioTimeStamp *,
                        AudioBufferList *out, const AudioTimeStamp *, void *data) {
    Stream &s = *(Stream *)data;
    if (s.kind == kOutput) {
        if (!out || !out->mNumberBuffers) return noErr;
        AudioBuffer &b = out->mBuffers[0];
        float *to = (float *)b.mData;
        UInt32 c = b.mNumberChannels, n = frames(b);
        // A device with one buffer per channel has the right side in the second one.
        float *right = c == 1 && out->mNumberBuffers > 1 && frames(out->mBuffers[1]) >= n
                           ? (float *)out->mBuffers[1].mData
                           : nullptr;
        for (UInt32 i = 0; i < n; i++) {
            float l = 0, r = 0;
            s.ring.pop(&l, &r);
            if (c >= 2) {
                to[i * c] = l;
                to[i * c + 1] = r;
            } else if (right) {
                to[i] = l;
                right[i] = r;
            } else {
                to[i] = (l + r) * 0.5f;
            }
        }
        return noErr;
    }
    if (!in || !in->mNumberBuffers) return noErr;
    // A tap is the last input stream, behind the inputs of the device itself.
    const AudioBuffer &b = in->mBuffers[s.kind == kInput ? 0 : in->mNumberBuffers - 1];
    const float *from = (const float *)b.mData;
    UInt32 c = b.mNumberChannels, n = frames(b);
    if (!n) return noErr;
    float loudest = 0, sent = 0, gain = s.gain.load(std::memory_order_relaxed);
    for (UInt32 i = 0; i < n * c; i++) loudest = std::max(loudest, fabsf(from[i]));
    note(s.peak, loudest);
    if (s.kind == kInput || s.kind == kCapture) {
        for (UInt32 i = 0; i < n; i++) s.ring.push(from[i * c], from[i * c + (c > 1)]);
    } else if (s.kind == kGain && out && out->mNumberBuffers) {
        AudioBuffer &to = out->mBuffers[0];
        float *mix = (float *)to.mData;
        UInt32 oc = to.mNumberChannels, m = std::min(n, frames(to));
        for (UInt32 i = 0; i < m; i++)
            for (UInt32 k = 0; k < oc; k++) {
                float v = k < c ? from[i * c + k] : 0;
                v = gain > 1 ? soft(v * gain) : v * gain;
                sent = std::max(sent, fabsf(v));
                mix[i * oc + k] = v;
            }
        note(s.sent, sent);
    }
    return noErr;
}

static void fail(char **error, NSString *what, OSStatus status) {
    if (error) *error = copyText([NSString stringWithFormat:@"Core Audio: %@ (%d)", what, (int)status]);
}
static double rateOf(AudioObjectID id) {
    Float64 rate = 0;
    get(id, address(kAudioDevicePropertyNominalSampleRate), &rate);
    return rate > 0 ? rate : 48000;
}
static AudioStreamBasicDescription stereo(double rate) {
    return {rate, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32, 0};
}
// Switches off streams the IOProc must not touch, so that an output never opens the microphone.
static void useStreams(Stream &s, bool input, UInt32 keep_last) {
    UInt32 count = (UInt32)objects(s.runs, address(kAudioDevicePropertyStreams, scopeOf(input))).size();
    if (count <= keep_last) return;
    std::vector<uint8_t> raw(sizeof(AudioHardwareIOProcStreamUsage) + count * sizeof(UInt32));
    auto usage = (AudioHardwareIOProcStreamUsage *)raw.data();
    usage->mIOProc = (void *)s.proc;
    usage->mNumberStreams = count;
    for (UInt32 i = 0; i < count; i++) usage->mStreamIsOn[i] = i >= count - keep_last;
    auto at = address(kAudioDevicePropertyIOProcStreamUsage, scopeOf(input));
    AudioObjectSetPropertyData(s.runs, &at, 0, nullptr, (UInt32)raw.size(), usage);
}

extern "C" void qm_stream_close(void *h) {
    Stream *s = (Stream *)h;
    if (s->proc) {
        AudioDeviceStop(s->runs, s->proc);
        AudioDeviceDestroyIOProcID(s->runs, s->proc);
    }
    if (s->tap) {
        if (s->runs) AudioHardwareDestroyAggregateDevice(s->runs);
        AudioHardwareDestroyProcessTap(s->tap);
    }
    if (s->convert) AudioConverterDispose(s->convert);
    delete s;
}

// Makes the converter for `runs` and starts it. Frees the stream on failure.
static void *start(Stream *s, char **error) {
    OSStatus status = noErr;
    s->rate = rateOf(s->runs);
    if (s->rate != 48000 && s->kind <= kCapture) {
        auto ours = stereo(48000), theirs = stereo(s->rate);
        bool out = s->kind == kOutput;
        status = AudioConverterNew(out ? &ours : &theirs, out ? &theirs : &ours, &s->convert);
    }
    if (status == noErr) status = AudioDeviceCreateIOProcID(s->runs, process, s, &s->proc);
    if (status == noErr) {
        if (s->kind == kOutput) useStreams(*s, true, 0);
        if (s->kind == kCapture || s->kind == kMeter) useStreams(*s, false, 0);
        if (s->kind >= kCapture) useStreams(*s, true, 1);
        status = AudioDeviceStart(s->runs, s->proc);
    }
    if (status == noErr) return s;
    fail(error, @"start", status);
    qm_stream_close(s);
    return nullptr;
}

extern "C" void *qm_stream_open(const char *uid, bool input, char **error) {
    AudioObjectID id = device(uid);
    if (!id || !hasStreams(id, input)) return fail(error, @"device not found", 0), nullptr;
    Stream *s = new Stream();
    s->kind = input ? kInput : kOutput;
    s->real = s->runs = id;
    return start(s, error);
}

static NSArray<NSNumber *> *numbers(const uint32_t *list, int n) {
    NSMutableArray *array = [NSMutableArray array];
    for (int i = 0; i < n; i++) [array addObject:@(list[i])];
    return array;
}
// mode 0: everything sent to the device except `list`. 1: level of `list`. 2: `list` muted and replayed
// with a gain on the device `to`.
extern "C" void *qm_tap_open(const char *uid, const char *to, const uint32_t *list, int n, int mode, float gain, char **error) {
    @autoreleasepool {
        AudioObjectID id = device(to);
        if (!device(uid) || !id || !hasStreams(id, false)) return fail(error, @"device not found", 0), nullptr;
        CATapDescription *what =
            mode == 0 ? [[CATapDescription alloc] initExcludingProcesses:numbers(list, n) andDeviceUID:text(uid) withStream:0]
                      : [[CATapDescription alloc] initWithProcesses:numbers(list, n) andDeviceUID:text(uid) withStream:0];
        what.name = @"QUANT";
        // A private tap dies with the process, so a crash cannot leave an app muted.
        what.privateTap = YES;
        what.muteBehavior = mode == 2 ? CATapMutedWhenTapped : CATapUnmuted;
        Stream *s = new Stream();
        s->kind = mode == 0 ? kCapture : mode == 1 ? kMeter : kGain;
        s->gain = gain;
        s->real = id;
        OSStatus status = AudioHardwareCreateProcessTap(what, &s->tap);
        if (status != noErr) return fail(error, @"tap", status), qm_stream_close(s), nullptr;
        NSDictionary *aggregate = @{
            @kAudioAggregateDeviceUIDKey : [kOwn stringByAppendingString:NSUUID.UUID.UUIDString],
            @kAudioAggregateDeviceNameKey : @"QUANT",
            @kAudioAggregateDeviceIsPrivateKey : @YES,
            @kAudioAggregateDeviceTapAutoStartKey : @YES,
            @kAudioAggregateDeviceMainSubDeviceKey : text(to),
            @kAudioAggregateDeviceSubDeviceListKey : @[ @{@kAudioSubDeviceUIDKey : text(to)} ],
            @kAudioAggregateDeviceTapListKey : @[ @{
                @kAudioSubTapUIDKey : what.UUID.UUIDString,
                @kAudioSubTapDriftCompensationKey : @YES,
            } ],
        };
        status = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggregate, &s->runs);
        if (status != noErr) return fail(error, @"aggregate device", status), qm_stream_close(s), nullptr;
        return start(s, error);
    }
}

// A microphone that other apps can choose. It needs no driver: a public device made from a tap, which carries
// what this process plays and keeps that out of the speakers. One for each process, until it ends.
static AudioObjectID micTap = 0;
extern "C" void qm_microphone_close(const char *uid) {
    if (AudioObjectID id = device(uid)) AudioHardwareDestroyAggregateDevice(id);
    if (micTap) AudioHardwareDestroyProcessTap(micTap);
    micTap = 0;
}
extern "C" bool qm_microphone_open(const char *uid, const char *name, char **error) {
    @autoreleasepool {
        // macOS keeps a public device after a crash.
        qm_microphone_close(uid);
        for (int i = 0; i < 50 && device(uid); i++) usleep(20000);
        auto at = address(kAudioHardwarePropertyTranslatePIDToProcessObject);
        pid_t me = getpid();
        AudioObjectID self = 0;
        UInt32 size = sizeof(self);
        AudioObjectGetPropertyData(kAudioObjectSystemObject, &at, sizeof(me), &me, &size, &self);
        if (!self) return fail(error, @"process", 0), false;
        CATapDescription *what = [[CATapDescription alloc] initStereoMixdownOfProcesses:@[ @(self) ]];
        what.name = text(name);
        what.privateTap = NO;
        what.muteBehavior = CATapMuted;
        OSStatus status = AudioHardwareCreateProcessTap(what, &micTap);
        if (status != noErr) return fail(error, @"tap", status), false;
        NSDictionary *aggregate = @{
            @kAudioAggregateDeviceUIDKey : text(uid),
            @kAudioAggregateDeviceNameKey : text(name),
            @kAudioAggregateDeviceIsPrivateKey : @NO,
            @kAudioAggregateDeviceTapListKey : @[ @{
                @kAudioSubTapUIDKey : what.UUID.UUIDString,
                @kAudioSubTapDriftCompensationKey : @YES,
            } ],
        };
        AudioObjectID made = 0;
        status = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggregate, &made);
        if (status == noErr) return true;
        qm_microphone_close(uid);
        return fail(error, @"microphone", status), false;
    }
}

// False when the device is gone or changed its sample rate.
extern "C" bool qm_stream_alive(void *h) {
    Stream &s = *(Stream *)h;
    UInt32 on = 0;
    return get(s.real, address(kAudioDevicePropertyDeviceIsAlive), &on) && on && rateOf(s.runs) == s.rate;
}

struct Feed {
    const float *from;
    UInt32 left;
};
// No more input for now, which is not the end of the stream.
static const OSStatus kDry = 'dry!';
static OSStatus feed(AudioConverterRef, UInt32 *packets, AudioBufferList *to, AudioStreamPacketDescription **,
                     void *data) {
    Feed &f = *(Feed *)data;
    if (!f.left) return *packets = 0, kDry;
    *packets = std::min(*packets, f.left);
    to->mBuffers[0] = {2, *packets * 8, (void *)f.from};
    f.from += *packets * 2;
    f.left -= *packets;
    return noErr;
}
static UInt32 convert(AudioConverterRef c, const float *from, UInt32 n, float *to, UInt32 room) {
    Feed f{from, n};
    AudioBufferList list{1, {{2, room * 8, to}}};
    UInt32 made = room;
    OSStatus status = AudioConverterFillComplexBuffer(c, feed, &f, &made, &list, nullptr);
    return status == noErr || status == kDry ? made : 0;
}

// Takes waiting stereo frames at 48 kHz.
extern "C" int qm_stream_read(void *h, float *out, int room) {
    Stream &s = *(Stream *)h;
    UInt32 wanted = s.convert ? (UInt32)(room * s.rate / 48000) : (UInt32)room;
    wanted = std::min(wanted, (UInt32)(s.scratch.size() / 2));
    float *to = s.convert ? s.scratch.data() : out;
    UInt32 n = 0;
    while (n < wanted && s.ring.pop(&to[n * 2], &to[n * 2 + 1])) n++;
    return s.convert ? (n ? convert(s.convert, to, n, out, room) : 0) : n;
}
// Takes stereo frames at 48 kHz while less than 50 ms wait.
extern "C" int qm_stream_write(void *h, const float *from, int n) {
    Stream &s = *(Stream *)h;
    size_t limit = (size_t)(s.rate * 0.05), used = s.ring.used();
    if (used >= limit) return 0;
    UInt32 take = std::min<UInt32>({(UInt32)n, (UInt32)((limit - used) * 48000 / s.rate) + 1, 1024});
    const float *ready = from;
    UInt32 count = take;
    if (s.convert) {
        count = convert(s.convert, from, take, s.scratch.data(), (UInt32)(s.scratch.size() / 2));
        ready = s.scratch.data();
    }
    for (UInt32 i = 0; i < count; i++) s.ring.push(ready[i * 2], ready[i * 2 + 1]);
    return take;
}
// Milliseconds of sound waiting to be played.
extern "C" int qm_stream_queued(void *h) {
    Stream &s = *(Stream *)h;
    return (int)(s.ring.used() * 1000 / s.rate);
}
extern "C" void qm_stream_gain(void *h, float gain) { ((Stream *)h)->gain = gain; }
// Loudest sample since the last call, of what came in or of what a gain tap sent on.
extern "C" float qm_stream_peak(void *h, bool sent) {
    Stream &s = *(Stream *)h;
    return (sent ? s.sent : s.peak).exchange(0);
}

// ---- Cues ----

// Plays a WAV from memory. A new sound ends the old one.
extern "C" void qm_play(const uint8_t *bytes, size_t n) {
  @autoreleasepool {
    NSData *wave = [NSData dataWithBytes:bytes length:n];
    static dispatch_queue_t queue = dispatch_queue_create("cz.breakthepattern.quant.cue", DISPATCH_QUEUE_SERIAL);
    static AVAudioPlayer *player;
    dispatch_async(queue, ^{
        [player stop];
        player = [[AVAudioPlayer alloc] initWithData:wave error:nil];
        [player play];
    });
  }
}
