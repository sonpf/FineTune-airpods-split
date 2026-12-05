// FineTuneOutputHelper <FineTune pid> <shared memory name>
// Output half of FineTune's split pipeline (2026-11-10 local patch, see README.md next to this file).
//
// FineTune reads app audio through process taps and processes it (volume, EQ). When one process both reads a tap
// (input) and plays to the device (output), macOS (audiomxd) classifies it as PlayAndRecord, bumps it to VoiceChat
// and gives it AirPods routing score 501, above media (301): an iPad can then never take the AirPods over. So
// FineTune now only reads + processes (input only -> "Record", score 200) and writes the result into shared memory;
// this helper only plays it (output only -> "MediaPlayback", score 201). The tapped app keeps its own media score.
//
// Per output device the helper runs one output-only IOProc (input streams switched off, see disable_input) that mixes
// every ACTIVE slot for that device whose rate and stream layout match the device. A device starts on audible audio
// (or, for a slot FineTune flags PRESTART — a crossfade/switch target whose previous ring was audible, or a restore —
// as soon as that generation appears) and stops after FT_STOP_LOOPS loops without audible audio for FT_IDLE_NS, so an
// idle Mac does not keep the AirPods busy. Released slots are RETIRING until every running IOProc finished two cycles
// since they left the masks, then FREE. The helper writes a heartbeat, echoes the generation it plays (READERGEN),
// and exits (unlinking the shared memory) when FineTune is gone.
// Reviews 2026-11-10: Opus 5.5 (x3) and Codex (Sol 6.1) — see ../finetune-split-reviews and README.md.
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <os/log.h>
#include <errno.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <signal.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include "ft_split_shm.h"

#define FT_IDLE_NS        (1500ull * 1000000ull)    /* no audible audio for 1.5 s -> device may stop (Apple: keep
                                                       silent playback after a pause under 2 s, WWDC23 10233) */
#define FT_PRESTART_MAX_NS (6000ull * 1000000ull)   /* a PRESTART hold is honoured for at most 6 s per generation
                                                       (FineTune's waits add up to 4.3 s) */
#define FT_HOLD_NS        (300ull * 1000000ull)     /* the device stays wanted this long after a hold ends */
#define FT_STOP_LOOPS     3                          /* consecutive idle loops before stopping (hysteresis) */
#define FT_PRIME_FRAMES   1024u                      /* minimum jitter buffer (~21 ms at 48 kHz) */
#define FT_CATCHUP_CYCLES 200u                       /* ~2 s of sustained extra latency -> drop it */
#define FT_CACHE_NS       (250ull * 1000000ull)      /* rate/layout of a stopped device is re-read every 250 ms */
#define FT_MAX_DEVICES    8

#ifndef CA_REALTIME_API
#define CA_REALTIME_API
#endif

static uint8_t *g_shm;
static char g_name[64];
static os_log_t g_log;
static volatile sig_atomic_t g_quit;

static inline uint8_t *slot_base(uint32_t i) { return g_shm + FT_HDR_SIZE + (size_t)i * FT_SLOT_STRIDE; }
static inline _Atomic uint32_t *u32p(uint8_t *b, size_t off) { return (_Atomic uint32_t *)(b + off); }
static inline _Atomic uint64_t *u64p(uint8_t *b, size_t off) { return (_Atomic uint64_t *)(b + off); }
static inline uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

typedef struct {
    uint32_t n;                    /* output streams */
    uint32_t ch[FT_MAX_STREAMS];   /* channels per stream */
} Layout;

typedef struct {
    char uid[256];
    AudioDeviceID dev;
    AudioDeviceIOProcID proc;
    bool running;
    double rate;                          /* device nominal rate (at start while running; cached while stopped) */
    Layout layout;                        /* device output stream layout (same) */
    uint64_t cachedNs;                    /* when rate/layout were read for a stopped device */
    UInt32 inputStreams;                  /* input stream count when started (a change forces a restart) */
    uint64_t lastAudibleNs;               /* newest audible write over all slots of this device (main loop) */
    uint64_t freshUntilNs;                /* a PRESTART slot generation keeps the device wanted until then */
    int idleLoops, missingLoops, startFailures;
    uint64_t nextStartNs;                 /* start backoff */
    uint64_t startedNs;                   /* when the device was last started (fast passes for 0.5 s after) */
    _Atomic uint32_t slotMask;            /* slots this IOProc mixes, written by the main loop */
    _Atomic uint64_t cycles;              /* completed IOProc cycles (retiring slots wait for 2 more); kept on reuse */
    /* IOProc-local state */
    uint32_t gen[FT_SLOT_COUNT];
    bool primed[FT_SLOT_COUNT];
    uint32_t excess[FT_SLOT_COUNT];
    float *scratch;                       /* IOProc: one slot's frames, copied and checked before they are mixed */
} Device;

static Device g_dev[FT_MAX_DEVICES];
/* A slot block is copied here first and mixed only if the writer did not lap it meanwhile, so a lapped slot drops
   only its own block (2026-11-11 re-review R04). Frames per cycle < FT_CAP_FRAMES / 2 (guard in io_proc). */
static float g_scratch[FT_MAX_DEVICES][(FT_CAP_FRAMES / 2) * FT_MAX_CH];
static uint64_t g_preSince[FT_SLOT_COUNT];                    /* main loop: when the current PRESTART hold was first seen */
static uint32_t g_seenGen[FT_SLOT_COUNT];                     /* main loop: generation last seen per slot */
static uint32_t g_warnGen[FT_SLOT_COUNT];
static bool g_retirePending[FT_SLOT_COUNT];                   /* FineTune released the slot; waiting for readers */
static uint64_t g_retireSnap[FT_SLOT_COUNT][FT_MAX_DEVICES];  /* device cycle counts when it left every mask */
static bool g_retireWasRunning[FT_SLOT_COUNT][FT_MAX_DEVICES];

CA_REALTIME_API
static OSStatus io_proc(AudioObjectID inDevice, const AudioTimeStamp *now, const AudioBufferList *in,
                        const AudioTimeStamp *inTime, AudioBufferList *out, const AudioTimeStamp *outTime, void *ctx) {
    Device *d = ctx;
    (void)inDevice; (void)now; (void)in; (void)inTime; (void)outTime;
    uint32_t frames = 0;
    for (UInt32 b = 0; b < out->mNumberBuffers; b++) {
        AudioBuffer *buf = &out->mBuffers[b];
        if (!buf->mData) continue;
        memset(buf->mData, 0, buf->mDataByteSize);
        uint32_t ch = buf->mNumberChannels ? buf->mNumberChannels : 1;
        uint32_t f = buf->mDataByteSize / (ch * sizeof(float));
        if (f > frames) frames = f;
    }
    bool mixed = false;
    uint32_t mask = frames ? atomic_load_explicit(&d->slotMask, memory_order_acquire) : 0;
    for (uint32_t i = 0; mask && i < FT_SLOT_COUNT; i++) {
        if (!(mask & (1u << i))) continue;
        uint8_t *s = slot_base(i);
        if (atomic_load_explicit(u32p(s, FT_SLOT_STATE), memory_order_acquire) != FT_STATE_ACTIVE) continue;
        uint32_t gen = atomic_load_explicit(u32p(s, FT_SLOT_GENERATION), memory_order_acquire);
        if (gen != d->gen[i]) {
            d->gen[i] = gen; d->primed[i] = false; d->excess[i] = 0;
            /* a new generation starts at its own write position: drop whatever an older one left unread */
            uint64_t start = atomic_load_explicit(u64p(s, FT_SLOT_GENSTART), memory_order_relaxed);
            uint64_t wnow = atomic_load_explicit(u64p(s, FT_SLOT_WRITEPOS), memory_order_acquire);
            atomic_store_explicit(u64p(s, FT_SLOT_READPOS), start <= wnow ? start : wnow, memory_order_release);
        }
        uint32_t slotCh = atomic_load_explicit(u32p(s, FT_SLOT_CHANNELS), memory_order_relaxed);
        if (!slotCh || slotCh > FT_MAX_CH) continue;
        /* jitter buffer: at least one writer cycle + one reader cycle + margin */
        uint64_t wf = atomic_load_explicit(u32p(s, FT_SLOT_WRITERFRAMES), memory_order_relaxed);
        uint64_t prime = wf + frames + 256;
        if (prime < FT_PRIME_FRAMES) prime = FT_PRIME_FRAMES;
        if (prime > FT_CAP_FRAMES / 4) prime = FT_CAP_FRAMES / 4;
        /* block sizes the ring cannot hold safely: leave this slot unplayed; FineTune's watchdog then plays it directly */
        if (2ull * frames + prime + wf >= FT_CAP_FRAMES || frames > FT_CAP_FRAMES / 2) continue;
        uint64_t w = atomic_load_explicit(u64p(s, FT_SLOT_WRITEPOS), memory_order_acquire);
        uint64_t r = atomic_load_explicit(u64p(s, FT_SLOT_READPOS), memory_order_relaxed);
        if (r > w) r = w;                                   /* writer restarted */
        uint64_t avail = w - r;
        uint64_t limit = FT_CAP_FRAMES - 2ull * frames - prime - wf;
        if (avail > limit) {                                /* fell behind (or was stopped): skip ahead */
            uint64_t keep = prime < avail ? prime : avail;
            r = w - keep;
            avail = keep;
        }
        if (!d->primed[i]) {
            /* a short sound that never fills the jitter buffer (the writer has been idle for two of its blocks) is
               played as it is; time based, so a writer with larger blocks than ours is not mistaken for one (re-review m2) */
            uint64_t lastWrite = atomic_load_explicit(u64p(s, FT_SLOT_LASTWRITE), memory_order_relaxed);
            uint64_t tnow = now_ns();
            double rate = d->rate > 0 ? d->rate : 48000.0;
            uint64_t idleNs = (uint64_t)(2.0 * (double)(wf ? wf : frames) / rate * 1e9) + 5000000ull;
            bool shortSound = avail > 0 && lastWrite && tnow > lastWrite && tnow - lastWrite > idleNs;
            if (avail < prime && !shortSound) { atomic_store_explicit(u64p(s, FT_SLOT_READPOS), r, memory_order_release); continue; }
            /* start with at most prime + one cycle of latency: a larger backlog (reader joined late) would otherwise
               stay as latency and be cut by the catch-up ~2 s later (audible skip) */
            if (avail > prime + frames) { r = w - (prime + frames); avail = prime + frames; }
            d->primed[i] = true;
            d->excess[i] = 0;
            atomic_store_explicit(u32p(s, FT_SLOT_READERGEN), gen, memory_order_release);   /* "playing it" */
        }
        /* latency only grows (a missed reader cycle leaves its data behind): drop sustained excess */
        if (avail > prime + 2ull * frames) {
            if (++d->excess[i] >= FT_CATCHUP_CYCLES) { r = w - prime; avail = prime; d->excess[i] = 0; }
        } else {
            d->excess[i] = 0;
        }
        uint32_t n = avail < frames ? (uint32_t)avail : frames;
        const float *data = (const float *)(s + FT_SLOT_HDR_SIZE);
        float *tmp = d->scratch;
        for (uint32_t f = 0; f < n; f++)
            memcpy(tmp + (size_t)f * FT_MAX_CH, data + (size_t)((r + f) & (FT_CAP_FRAMES - 1)) * FT_MAX_CH,
                   slotCh * sizeof(float));
        /* seqlock-style check: did the writer (including the block it may be writing now) lap what we copied? */
        atomic_thread_fence(memory_order_acquire);
        uint64_t w2 = atomic_load_explicit(u64p(s, FT_SLOT_WRITEPOS), memory_order_relaxed);
        if (w2 + wf - r > FT_CAP_FRAMES) {
            /* this thread was held up for several cycles: drop this slot's block rather than play mixed-up samples */
            d->primed[i] = false;
            atomic_store_explicit(u64p(s, FT_SLOT_READPOS), w2, memory_order_release);
            continue;
        }
        uint32_t chOff = 0;
        for (UInt32 b = 0; b < out->mNumberBuffers; b++) {
            AudioBuffer *buf = &out->mBuffers[b];
            uint32_t ch = buf->mNumberChannels ? buf->mNumberChannels : 1;
            if (buf->mData) {
                float *o = buf->mData;
                for (uint32_t f = 0; f < n; f++) {
                    const float *src = tmp + (size_t)f * FT_MAX_CH;
                    for (uint32_t c = 0; c < ch && chOff + c < slotCh; c++) o[f * ch + c] += src[chOff + c];
                }
            }
            chOff += ch;
        }
        r += n;
        if (n < frames) d->primed[i] = false;              /* underrun: build the buffer up again */
        atomic_store_explicit(u64p(s, FT_SLOT_READPOS), r, memory_order_release);
        mixed = true;
    }
    if (mixed) {
        /* never hand NaN/Inf or runaway values to the device */
        for (UInt32 b = 0; b < out->mNumberBuffers; b++) {
            AudioBuffer *buf = &out->mBuffers[b];
            if (!buf->mData) continue;
            float *o = buf->mData;
            uint32_t count = buf->mDataByteSize / sizeof(float);
            for (uint32_t k = 0; k < count; k++) {
                float v = o[k];
                if (!(v == v)) o[k] = 0.0f;
                else if (v > 4.0f) o[k] = 4.0f;
                else if (v < -4.0f) o[k] = -4.0f;
            }
        }
    }
    atomic_fetch_add_explicit(&d->cycles, 1, memory_order_release);   /* every return path counts */
    return noErr;
}

static AudioDeviceID device_for_uid(const char *uid) {
    CFStringRef s = CFStringCreateWithCString(NULL, uid, kCFStringEncodingUTF8);
    if (!s) return kAudioObjectUnknown;
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 size = sizeof(dev);
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    OSStatus e = AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof(s), &s, &size, &dev);
    CFRelease(s);
    return e == noErr ? dev : kAudioObjectUnknown;
}

static double nominal_rate(AudioDeviceID dev) {
    Float64 r = 0;
    UInt32 size = sizeof(r);
    AudioObjectPropertyAddress a = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    return AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &r) == noErr ? r : 0;
}

/* -1 = could not read */
static long stream_count(AudioDeviceID dev, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress sa = { kAudioDevicePropertyStreams, scope, kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(dev, &sa, 0, NULL, &sz) != noErr) return -1;
    return (long)(sz / sizeof(AudioStreamID));
}

static bool output_layout(AudioDeviceID dev, Layout *l) {
    memset(l, 0, sizeof(*l));
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &sz) != noErr || sz == 0) return false;
    AudioBufferList *abl = malloc(sz);
    if (!abl) return false;
    bool ok = AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, abl) == noErr && abl->mNumberBuffers <= FT_MAX_STREAMS;
    if (ok) {
        l->n = abl->mNumberBuffers;
        for (UInt32 i = 0; i < abl->mNumberBuffers; i++) l->ch[i] = abl->mBuffers[i].mNumberChannels;
    }
    free(abl);
    return ok;
}

/* A new IOProc uses every stream in both directions. On a device with a microphone (USB headset) that would run the
   input too: the orange indicator, a TCC prompt, and this process becoming PlayAndRecord -> VoiceChat -> 501 again.
   Output-only devices answer noErr with 0 streams (checked on this Mac); an error is not "no input". */
static bool disable_input(AudioDeviceID dev, AudioDeviceIOProcID proc, UInt32 *count) {
    long n = stream_count(dev, kAudioObjectPropertyScopeInput);
    if (n < 0) return false;
    *count = (UInt32)n;
    if (n == 0) return true;
    size_t size = offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + (size_t)n * sizeof(UInt32);
    AudioHardwareIOProcStreamUsage *u = calloc(1, size);
    if (!u) return false;
    u->mIOProc = (void *)proc;
    u->mNumberStreams = (UInt32)n;
    AudioObjectPropertyAddress ua = { kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain };
    OSStatus e = AudioObjectSetPropertyData(dev, &ua, 0, NULL, (UInt32)size, u);
    free(u);
    if (e != noErr) os_log_error(g_log, "could not switch off %ld input stream(s): %d", n, (int)e);
    return e == noErr;
}

/* The main loop marks its work phase (every HAL call it makes; AudioDeviceStart/Stop can block for seconds on
   Bluetooth). FineTune excuses a stale heartbeat for up to 8 s of one phase and does not judge rings while a phase is
   long (2026-11-11 re-reviews: a heartbeat thread had made a stuck main loop look healthy). */
static inline void hal_busy(bool busy) {
    atomic_store_explicit(u64p(g_shm, FT_HDR_BUSYSINCE), busy ? now_ns() : 0, memory_order_release);
}

static void stop_device(Device *d) {
    atomic_store_explicit(&d->slotMask, 0, memory_order_release);
    if (d->proc) {
        hal_busy(true);   /* new phase start: FineTune's 8 s allowance is per blocking call */
        AudioDeviceStop(d->dev, d->proc);
        AudioDeviceDestroyIOProcID(d->dev, d->proc);   /* waits for a running callback to finish */
    }
    d->proc = NULL;
    d->running = false;
    d->cachedNs = 0;
    for (uint32_t i = 0; i < FT_SLOT_COUNT; i++) { d->primed[i] = false; d->excess[i] = 0; }
}

static bool start_device(Device *d) {
    d->dev = device_for_uid(d->uid);
    if (d->dev == kAudioObjectUnknown) return false;
    d->rate = nominal_rate(d->dev);
    output_layout(d->dev, &d->layout);
    hal_busy(true);   /* new phase start (see stop_device) */
    if (AudioDeviceCreateIOProcID(d->dev, io_proc, d, &d->proc) != noErr) { d->proc = NULL; return false; }
    bool ok = disable_input(d->dev, d->proc, &d->inputStreams) && AudioDeviceStart(d->dev, d->proc) == noErr;
    if (!ok) {
        AudioDeviceDestroyIOProcID(d->dev, d->proc);
        d->proc = NULL;
        return false;
    }
    d->running = true;
    d->startedNs = now_ns();
    d->missingLoops = 0;
    os_log(g_log, "started %{public}s (%.0f Hz)", d->uid, d->rate);
    return true;
}

static Device *device_named(const char *uid) {
    for (int i = 0; i < FT_MAX_DEVICES; i++) if (g_dev[i].uid[0] && strcmp(g_dev[i].uid, uid) == 0) return &g_dev[i];
    for (int i = 0; i < FT_MAX_DEVICES; i++) if (!g_dev[i].uid[0] && !g_dev[i].running) {
        uint64_t cycles = atomic_load(&g_dev[i].cycles);   /* keep: retiring slots compare against it */
        memset(&g_dev[i], 0, sizeof(Device));
        atomic_store(&g_dev[i].cycles, cycles);
        strlcpy(g_dev[i].uid, uid, sizeof(g_dev[i].uid));
        g_dev[i].scratch = g_scratch[i];
        memset(g_scratch[i], 0, sizeof(g_scratch[i]));   /* fault its pages in here, not in the first IOProc cycle */
        return &g_dev[i];
    }
    return NULL;
}

/* Rate and layout of a device used for the mask: live values while running, a 250 ms cache otherwise. */
static bool device_format(Device *d, uint64_t t, double *rate, const Layout **layout) {
    if (!d->running && (!d->cachedNs || t - d->cachedNs > FT_CACHE_NS)) {
        AudioDeviceID dev = device_for_uid(d->uid);
        d->rate = dev != kAudioObjectUnknown ? nominal_rate(dev) : 0;
        if (dev == kAudioObjectUnknown || !output_layout(dev, &d->layout)) memset(&d->layout, 0, sizeof(d->layout));
        d->cachedNs = t;
    }
    *rate = d->rate;
    *layout = &d->layout;
    return d->rate > 0 && d->layout.n > 0;
}

static bool layout_matches(uint8_t *s, const Layout *l) {
    uint32_t n = *(uint32_t *)(s + FT_SLOT_NSTREAMS);
    if (n != l->n) return false;
    for (uint32_t k = 0; k < n && k < FT_MAX_STREAMS; k++)
        if (*(uint32_t *)(s + FT_SLOT_STREAMCH + 4 * k) != l->ch[k]) return false;
    return true;
}

static void on_signal(int sig) { (void)sig; g_quit = 1; }

int main(int argc, char **argv) {
    g_log = os_log_create("com.finetuneapp.FineTune", "OutputHelper");
    if (argc < 3 || strncmp(argv[2], FT_SHM_PREFIX, strlen(FT_SHM_PREFIX)) != 0 || strlen(argv[2]) >= sizeof(g_name)) {
        os_log_error(g_log, "usage: FineTuneOutputHelper <FineTune pid> <%{public}s<pid>>", FT_SHM_PREFIX);
        return 2;
    }
    pid_t parent = (pid_t)atoi(argv[1]);
    strlcpy(g_name, argv[2], sizeof(g_name));
    signal(SIGTERM, on_signal); signal(SIGINT, on_signal); signal(SIGHUP, on_signal);

    /* Created once per FineTune process and kept across helper restarts, so FineTune's mapping stays valid. */
    int fd = shm_open(g_name, O_CREAT | O_RDWR, 0600);
    if (fd < 0) { os_log_error(g_log, "shm_open %{public}s failed: %d", g_name, errno); return 1; }
    struct stat st;
    if (fstat(fd, &st) != 0) { close(fd); return 1; }
    if (st.st_size == 0 && ftruncate(fd, FT_SHM_SIZE) != 0) { os_log_error(g_log, "ftruncate failed: %d", errno); close(fd); return 1; }
    /* macOS rounds a shared memory object up to whole pages (16 KB on Apple silicon): compare with >=, not == */
    if (st.st_size != 0 && st.st_size < (off_t)FT_SHM_SIZE) {
        os_log_error(g_log, "%{public}s has size %lld, expected at least %u", g_name, (long long)st.st_size, (unsigned)FT_SHM_SIZE);
        close(fd);
        return 3;
    }
    g_shm = mmap(NULL, FT_SHM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (g_shm == MAP_FAILED) { os_log_error(g_log, "mmap failed: %d", errno); return 1; }
    if (atomic_load(u32p(g_shm, FT_HDR_MAGIC)) != FT_MAGIC || *(uint32_t *)(g_shm + FT_HDR_VERSION) != FT_VERSION) {
        memset(g_shm, 0, FT_HDR_SIZE);
        for (uint32_t i = 0; i < FT_SLOT_COUNT; i++) memset(slot_base(i), 0, FT_SLOT_HDR_SIZE);
        *(uint32_t *)(g_shm + FT_HDR_VERSION) = FT_VERSION;
        *(uint32_t *)(g_shm + FT_HDR_SLOTS) = FT_SLOT_COUNT;
        *(uint32_t *)(g_shm + FT_HDR_CAP) = FT_CAP_FRAMES;
        *(uint32_t *)(g_shm + FT_HDR_MAXCH) = FT_MAX_CH;
        atomic_store_explicit(u32p(g_shm, FT_HDR_MAGIC), FT_MAGIC, memory_order_release);
    }
    for (uint32_t i = 0; i < FT_SLOT_COUNT; i++) {
        uint8_t *s = slot_base(i);
        /* no IOProc of ours exists yet: slots a previous helper left RETIRING are free */
        if (atomic_load(u32p(s, FT_SLOT_STATE)) == FT_STATE_RETIRING)
            atomic_store_explicit(u32p(s, FT_SLOT_STATE), FT_STATE_FREE, memory_order_release);
        /* a respawned helper must not treat every existing slot as new (that pre-started every device) */
        g_seenGen[i] = atomic_load(u32p(s, FT_SLOT_GENERATION));
    }
    hal_busy(false);
    atomic_store(u32p(g_shm, FT_HDR_HELPER_PID), (uint32_t)getpid());
    os_log(g_log, "running for FineTune %d on %{public}s", (int)parent, g_name);

    bool parentGone = false;
    for (uint64_t loops = 0; !g_quit; loops++) {
        if (getppid() != parent || kill(parent, 0) != 0) { parentGone = true; break; }
        uint64_t t = now_ns();
        atomic_store_explicit(u64p(g_shm, FT_HDR_HEARTBEAT), t, memory_order_release);
        hal_busy(true);

        /* running devices: rate change every 4 passes (A2DP <-> SCO), identity, input streams and layout every 25 */
        for (int di = 0; di < FT_MAX_DEVICES; di++) {
            Device *d = &g_dev[di];
            if (!d->running) continue;
            if (loops % 4 == 0) {
                double cur = nominal_rate(d->dev);
                if (cur > 0 && fabs(cur - d->rate) > 1.0) {
                    stop_device(d);
                    os_log(g_log, "%{public}s changed to %.0f Hz; restarting", d->uid, cur);
                    continue;
                }
            }
            if (loops % 25 == 0) {
                AudioDeviceID cur = device_for_uid(d->uid);
                if (cur == kAudioObjectUnknown) {
                    if (++d->missingLoops >= 3) { stop_device(d); os_log(g_log, "%{public}s vanished", d->uid); }
                } else if (cur != d->dev) {
                    stop_device(d);                          /* replaced (reconnect): restarted below */
                } else {
                    d->missingLoops = 0;
                    long ins = stream_count(d->dev, kAudioObjectPropertyScopeInput);
                    Layout now_layout;
                    if (ins >= 0 && (UInt32)ins != d->inputStreams) {
                        stop_device(d);                      /* e.g. a call profile added a microphone stream */
                        os_log(g_log, "%{public}s input streams changed; restarting with them off", d->uid);
                    } else if (output_layout(d->dev, &now_layout) && memcmp(&now_layout, &d->layout, sizeof(Layout)) != 0) {
                        stop_device(d);                      /* rings are matched against the new layout below */
                        os_log(g_log, "%{public}s output layout changed; restarting", d->uid);
                    }
                }
            }
        }

        uint32_t masks[FT_MAX_DEVICES] = {0};
        bool referenced[FT_MAX_DEVICES] = {0};
        bool anyActive = false, anyBusy = false, anyRunning = false;
        for (uint32_t i = 0; i < FT_SLOT_COUNT; i++) {
            uint8_t *s = slot_base(i);
            if (atomic_load_explicit(u32p(s, FT_SLOT_STATE), memory_order_acquire) != FT_STATE_ACTIVE) continue;
            char uid[256];
            memcpy(uid, s + FT_SLOT_DEVICEUID, sizeof(uid));
            uid[255] = 0;
            if (!uid[0]) continue;
            Device *d = device_named(uid);
            if (!d) continue;
            anyActive = true;
            referenced[d - g_dev] = true;   /* keep its entry (and 250 ms cache) even while this slot is not played */
            uint32_t gen = atomic_load_explicit(u32p(s, FT_SLOT_GENERATION), memory_order_acquire);
            if (gen != g_seenGen[i]) { g_seenGen[i] = gen; g_preSince[i] = 0; }
            /* pre-start only while FineTune holds PRESTART (crossfade/switch target of an audible tap);
               bounded so a hold FineTune never cleared cannot keep a device (the AirPods) busy */
            if (atomic_load_explicit(u32p(s, FT_SLOT_PRESTART), memory_order_relaxed)) {
                if (!g_preSince[i]) g_preSince[i] = t;
                if (t - g_preSince[i] < FT_PRESTART_MAX_NS && t + FT_HOLD_NS > d->freshUntilNs) d->freshUntilNs = t + FT_HOLD_NS;
            } else {
                g_preSince[i] = 0;
            }
            double devRate;
            const Layout *layout;
            if (!device_format(d, t, &devRate, &layout)) continue;
            double rate = *(double *)(s + FT_SLOT_SAMPLERATE);
            bool rateOK = rate <= 0 || fabs(rate - devRate) <= 1.0;
            if (!rateOK || !layout_matches(s, layout)) {
                /* not played: FineTune's watchdog switches that tap to direct output */
                if (g_warnGen[i] != gen) {
                    g_warnGen[i] = gen;
                    os_log_error(g_log, "slot %u (%.0f Hz) does not match %{public}s (%.0f Hz, %u streams); not played",
                                 i, rate, uid, devRate, layout->n);
                }
                continue;
            }
            masks[d - g_dev] |= 1u << i;
            if (atomic_load_explicit(u32p(s, FT_SLOT_ACCEPTEDGEN), memory_order_relaxed) != gen)
                atomic_store_explicit(u32p(s, FT_SLOT_ACCEPTEDGEN), gen, memory_order_release);
            uint64_t aud = atomic_load_explicit(u64p(s, FT_SLOT_LASTAUDIBLE), memory_order_relaxed);
            if (aud > d->lastAudibleNs) d->lastAudibleNs = aud;
        }
        for (int di = 0; di < FT_MAX_DEVICES; di++) {
            Device *d = &g_dev[di];
            if (!d->uid[0]) continue;
            atomic_store_explicit(&d->slotMask, masks[di], memory_order_release);
            uint64_t last = d->lastAudibleNs;
            /* the writer may store a timestamp newer than t while we scan: that is audible, not 584 years old */
            bool audible = last && (last >= t || t - last < FT_IDLE_NS);
            bool fresh = d->freshUntilNs > t;
            bool want = masks[di] && (audible || fresh);
            if (want) {
                d->idleLoops = 0;
                if (!d->running && t >= d->nextStartNs) {
                    if (start_device(d)) {
                        d->startFailures = 0;
                    } else {
                        int k = d->startFailures < 5 ? d->startFailures : 5;
                        uint64_t backoff = (250ull * 1000000ull) << k;
                        if (backoff > 5ull * 1000000000ull) backoff = 5ull * 1000000000ull;
                        d->nextStartNs = t + backoff;
                        if (++d->startFailures == 1) os_log_error(g_log, "could not start %{public}s; retrying with backoff", d->uid);
                    }
                }
            } else if (d->running && ++d->idleLoops >= FT_STOP_LOOPS) {
                stop_device(d);
                os_log(g_log, "idle, released %{public}s", d->uid);
            }
            if (fresh || (d->running && t - d->startedNs < 500000000ull)) anyBusy = true;
            if (d->running) anyRunning = true;
            if (!referenced[di] && !d->running && !audible && !fresh) d->uid[0] = 0;   /* forget devices no slot uses */
        }
        /* Retire: a released slot becomes FREE (reusable by FineTune) only after every device that was running when
           it left the masks completed two more IOProc cycles (or stopped), so no callback can still be reading it. */
        for (uint32_t i = 0; i < FT_SLOT_COUNT; i++) {
            _Atomic uint32_t *state = u32p(slot_base(i), FT_SLOT_STATE);
            if (atomic_load_explicit(state, memory_order_acquire) != FT_STATE_RETIRING) { g_retirePending[i] = false; continue; }
            anyBusy = true;
            if (!g_retirePending[i]) {
                for (int di = 0; di < FT_MAX_DEVICES; di++) {
                    g_retireSnap[i][di] = atomic_load_explicit(&g_dev[di].cycles, memory_order_acquire);
                    g_retireWasRunning[i][di] = g_dev[di].running;
                }
                g_retirePending[i] = true;
                continue;
            }
            bool safe = true;
            for (int di = 0; di < FT_MAX_DEVICES; di++)
                if (g_retireWasRunning[i][di] && g_dev[di].running &&
                    atomic_load_explicit(&g_dev[di].cycles, memory_order_acquire) < g_retireSnap[i][di] + 2) safe = false;
            if (safe) {
                g_retirePending[i] = false;
                atomic_store_explicit(state, FT_STATE_FREE, memory_order_release);
            }
        }
        /* end of the work phase: fresh heartbeat first, then clear the mark (FineTune reads them in the other order),
           so a long phase that completes is never seen as "stale heartbeat, not busy" (re-review 3 Codex F02) */
        atomic_store_explicit(u64p(g_shm, FT_HDR_HEARTBEAT), now_ns(), memory_order_release);
        hal_busy(false);
        usleep(anyBusy ? 10000 : anyRunning ? 30000 : anyActive ? 50000 : 100000);
    }
    for (int di = 0; di < FT_MAX_DEVICES; di++) if (g_dev[di].running) stop_device(&g_dev[di]);
    if (!parentGone && (getppid() != parent || kill(parent, 0) != 0)) parentGone = true;   /* signalled after it died */
    if (parentGone) shm_unlink(g_name);   /* FineTune is gone: nobody will map this object again */
    os_log(g_log, "exiting (%{public}s)", parentGone ? "FineTune gone" : "signal");
    return 0;
}
