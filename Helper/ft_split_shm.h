// Shared-memory layout between FineTune (writer) and FineTuneOutputHelper (reader).
// 2026-11-10, local patch (Claude) — see Helper/README.md for why the output is split into a second process.
//
// The layout is defined by byte offsets, not a C struct, because the Swift writer
// (FineTune/Audio/Engine/SplitOutput.swift) addresses the same memory with the same numbers.
// Keep both files in sync. All multi-byte fields are naturally aligned.
//
// One object per FineTune process: FineTune passes the name "/ftsplit4.<FineTune pid>" to the helper (argv[2]);
// the helper creates it (FineTune cannot call the variadic shm_open with O_CREAT from Swift), keeps it across its own
// restarts, and unlinks it when FineTune is gone. Changing any size below needs a new FT_VERSION and name prefix.
#ifndef FT_SPLIT_SHM_H
#define FT_SPLIT_SHM_H

#define FT_SHM_PREFIX        "/ftsplit4."     /* + FineTune pid; macOS limits names to 31 bytes */
#define FT_MAGIC             0x46545331u      /* 'FTS1' */
#define FT_VERSION           4u

#define FT_SLOT_COUNT        32u
#define FT_CAP_FRAMES        8192u            /* per slot ring, power of two (~170 ms at 48 kHz) */
#define FT_MAX_CH            8u               /* interleaved channels per frame, summed over output streams */
#define FT_MAX_STREAMS       8u

/* header (4096 bytes) */
#define FT_HDR_MAGIC         0    /* u32, written last by the helper */
#define FT_HDR_VERSION       4    /* u32 */
#define FT_HDR_SLOTS         8    /* u32 */
#define FT_HDR_CAP           12   /* u32 */
#define FT_HDR_MAXCH         16   /* u32 */
#define FT_HDR_HELPER_PID    20   /* u32, written by the helper */
#define FT_HDR_HEARTBEAT     24   /* u64 ns, written by the helper's main loop every pass (FineTune's watchdog reads it) */
#define FT_HDR_BUSYSINCE     32   /* u64 ns: the main loop is in its work phase (HAL calls; AudioDeviceStart/Stop can take
                                     seconds on Bluetooth) since this time; 0 = sleeping between passes. FineTune excuses a
                                     stale heartbeat for up to 8 s of one such phase, but never calls the helper healthy
                                     while a phase is older than 300 ms */
#define FT_HDR_SIZE          4096

/* slot header (512 bytes), followed by float data[FT_CAP_FRAMES * FT_MAX_CH] */
#define FT_SLOT_STATE        0    /* u32: 0 free, 1 being set up, 2 active, 3 retiring */
#define FT_SLOT_GENERATION   4    /* u32: +1 on every claim */
#define FT_SLOT_CHANNELS     8    /* u32: interleaved channels per frame */
#define FT_SLOT_NSTREAMS     12   /* u32 */
#define FT_SLOT_SAMPLERATE   16   /* f64 */
#define FT_SLOT_WRITEPOS     24   /* u64 frames, writer only */
#define FT_SLOT_READPOS      32   /* u64 frames, reader only */
#define FT_SLOT_LASTWRITE    40   /* u64 ns (clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) */
#define FT_SLOT_LASTAUDIBLE  48   /* u64 ns, last write that held a non-silent sample */
#define FT_SLOT_STREAMCH     56   /* u32[FT_MAX_STREAMS] channels per output stream */
#define FT_SLOT_DEVICEUID    96   /* char[256], NUL-terminated output device UID */
#define FT_SLOT_WRITERFRAMES 352  /* u32: frames per writer IO cycle (sizes the reader's jitter buffer) */
#define FT_SLOT_READERGEN    356  /* u32: generation the helper has started playing (FineTune waits for it before a crossfade) */
#define FT_SLOT_PRESTART     360  /* u32: hold flag set and cleared by FineTune: while 1 the helper keeps the device running
                                     before audio arrives (crossfade/switch target of an audible tap), for at most 6 s
                                     per generation and helper life; 0 = the device runs on audible audio */
#define FT_SLOT_ACCEPTEDGEN  364  /* u32: generation the helper's main loop accepted (rate/layout match, in its mix mask);
                                     a restore waits for it instead of pre-starting the device */
#define FT_SLOT_GENSTART     368  /* u64: write position at which the current generation starts. A reader seeing a new
                                     generation starts there, so the write position never has to move backwards and an
                                     older backlog is never played into a new generation (re-review 3 Codex F04) */
#define FT_SLOT_HDR_SIZE     512

#define FT_STATE_FREE        0u
#define FT_STATE_SETUP       1u
#define FT_STATE_ACTIVE      2u
#define FT_STATE_RETIRING    3u   /* released by FineTune; the helper sets FREE once no IOProc can still read it */

#define FT_SLOT_STRIDE       (FT_SLOT_HDR_SIZE + FT_CAP_FRAMES * FT_MAX_CH * 4u)
#define FT_SHM_SIZE          (FT_HDR_SIZE + FT_SLOT_COUNT * FT_SLOT_STRIDE)

#endif
