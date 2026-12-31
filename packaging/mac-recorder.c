// Raw microphone recorder for macOS 10.13: default input as s16le mono 16 kHz PCM on stdout.
//
// The Mac has clang but no ffmpeg or sox; Zig 0.17.1 on the hub ships only Darwin's libSystem
// stub and libc headers, no AudioToolbox framework or SDK headers, so this one small C file is
// the written exception in docs/design.md. Build it on the Mac with its own clang:
//
//   clang -O2 -Wall -Wextra -o mac-recorder packaging/mac-recorder.c -framework AudioToolbox -framework CoreFoundation
//
// The mic is open only while this process runs. It stops on SIGINT, SIGTERM, SIGHUP, or as
// soon as its stdout reader goes away (EPIPE/write error, e.g. the SSH connection died), and
// disposes the audio queue before exiting so the input device is released.
#include <AudioToolbox/AudioToolbox.h>
#include <errno.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t stop_requested = 0;
static volatile sig_atomic_t write_failed = 0;

static void on_signal(int sig) {
    (void)sig;
    stop_requested = 1;
}

static void write_all(const void *data, size_t len) {
    const unsigned char *p = data;
    while (len > 0) {
        ssize_t n = write(STDOUT_FILENO, p, len);
        if (n > 0) {
            p += n;
            len -= (size_t)n;
        } else if (n < 0 && errno == EINTR && !stop_requested) {
            continue;
        } else {
            write_failed = 1;
            return;
        }
    }
}

static void input_callback(void *user_data, AudioQueueRef queue, AudioQueueBufferRef buffer,
                           const AudioTimeStamp *start_time, UInt32 packet_count,
                           const AudioFormatListItem *format,
                           const AudioStreamPacketDescription *packet_desc) {
    (void)user_data;
    (void)start_time;
    (void)packet_count;
    (void)format;
    (void)packet_desc;
    if (stop_requested || write_failed) return;
    if (buffer->mAudioDataByteSize > 0) {
        write_all(buffer->mAudioData, buffer->mAudioDataByteSize);
    }
    if (!stop_requested && !write_failed) {
        AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
    }
}

int main(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
    struct sigaction ign;
    memset(&ign, 0, sizeof(ign));
    ign.sa_handler = SIG_IGN;
    sigemptyset(&ign.sa_mask);
    sigaction(SIGPIPE, &ign, NULL);

    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = 16000.0;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    format.mFramesPerPacket = 1;
    format.mChannelsPerFrame = 1;
    format.mBitsPerChannel = 16;
    format.mBytesPerFrame = 2;
    format.mBytesPerPacket = 2;

    AudioQueueRef queue = NULL;
    OSStatus status = AudioQueueNewInput(&format, input_callback, NULL, NULL, NULL, 0, &queue);
    if (status != noErr) {
        fprintf(stderr, "mac-recorder: cannot open input audio queue (%d)\n", (int)status);
        return 1;
    }

    // 8 buffers of 100 ms each at 16 kHz mono s16le.
    const UInt32 buffer_bytes = 3200;
    for (int i = 0; i < 8; i++) {
        AudioQueueBufferRef buffer = NULL;
        status = AudioQueueAllocateBuffer(queue, buffer_bytes, &buffer);
        if (status == noErr) status = AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
        if (status != noErr) {
            fprintf(stderr, "mac-recorder: cannot start input buffers (%d)\n", (int)status);
            AudioQueueDispose(queue, true);
            return 1;
        }
    }

    status = AudioQueueStart(queue, NULL);
    if (status != noErr) {
        fprintf(stderr, "mac-recorder: cannot start input queue (%d)\n", (int)status);
        AudioQueueDispose(queue, true);
        return 1;
    }

    // The launcher is our parent. If it is killed even with SIGKILL it cannot clean us up;
    // reparenting (getppid changes) stops the mic by itself, and closing stdout ends SSH.
    const pid_t parent = getppid();
    while (!stop_requested && !write_failed) {
        if (getppid() != parent) {
            stop_requested = 1;
            break;
        }
        struct timespec pause = {0, 50 * 1000 * 1000};
        nanosleep(&pause, NULL);
    }

    // Immediate stop; disposing releases the input device even if a buffer callback is late.
    AudioQueueStop(queue, true);
    AudioQueueDispose(queue, true);

    if (write_failed) {
        fprintf(stderr, "mac-recorder: write failed\n");
        return 1;
    }
    return 0;
}
