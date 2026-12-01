#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void check(OSStatus status, const char *operation) {
    if (status != noErr) {
        fprintf(stderr, "%s failed (%d)\n", operation, (int)status);
        exit(EXIT_FAILURE);
    }
}

static SInt64 frame_argument(const char *argument) {
    char *end;
    errno = 0;
    long long frames = strtoll(argument, &end, 10);
    if (errno || end == argument || *end || frames < 0) {
        fprintf(stderr, "invalid frame argument: %s\n", argument);
        exit(EXIT_FAILURE);
    }
    return frames;
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "usage: %s PATH START_FRAME FRAME_COUNT\n", argv[0]);
        return EXIT_FAILURE;
    }

    SInt64 start = frame_argument(argv[2]);
    SInt64 remaining = frame_argument(argv[3]);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL,
        (const UInt8 *)argv[1], (CFIndex)strlen(argv[1]), false);
    if (!url) {
        return EXIT_FAILURE;
    }
    ExtAudioFileRef input = NULL;
    OSStatus status = ExtAudioFileOpenURL(url, &input);
    CFRelease(url);
    check(status, "open audio file");

    AudioStreamBasicDescription source;
    UInt32 size = sizeof(source);
    check(ExtAudioFileGetProperty(input, kExtAudioFileProperty_FileDataFormat,
        &size, &source), "read source format");
    if (source.mChannelsPerFrame != 1 || source.mSampleRate != 24000 ||
        (source.mFormatID != kAudioFormatFLAC &&
         source.mFormatID != kAudioFormatAppleLossless)) {
        fprintf(stderr, "expected the mono 24 kHz lossless fixture\n");
        return EXIT_FAILURE;
    }

    AudioStreamBasicDescription pcm = {
        .mSampleRate = source.mSampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 2,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 2,
        .mChannelsPerFrame = 1,
        .mBitsPerChannel = 16,
    };
    check(ExtAudioFileSetProperty(input, kExtAudioFileProperty_ClientDataFormat,
        sizeof(pcm), &pcm), "set PCM format");
    if (start) {
        check(ExtAudioFileSeek(input, start), "seek to frame");
    }

    SInt16 samples[1024];
    while (remaining) {
        UInt32 frames = remaining < 1024 ? (UInt32)remaining : 1024;
        AudioBufferList buffer = {1, {{1, frames * sizeof(samples[0]), samples}}};
        check(ExtAudioFileRead(input, &frames, &buffer), "decode PCM");
        if (!frames || fwrite(samples, sizeof(samples[0]), frames, stdout) != frames
            || fflush(stdout)) {
            fprintf(stderr, "short PCM stream\n");
            return EXIT_FAILURE;
        }
        remaining -= frames;
    }

    check(ExtAudioFileDispose(input), "close audio file");
    return EXIT_SUCCESS;
}
