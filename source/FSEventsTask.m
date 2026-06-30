/*
    Copyright (c) 2004-2025, Sveinbjorn Thordarson <sveinbjorn@sveinbjorn.org>
    All rights reserved.

    Redistribution and use in source and binary forms, with or without modification,
    are permitted provided that the following conditions are met:

    1. Redistributions of source code must retain the above copyright notice, this
    list of conditions and the following disclaimer.

    2. Redistributions in binary form must reproduce the above copyright notice, this
    list of conditions and the following disclaimer in the documentation and/or other
    materials provided with the distribution.

    3. Neither the name of the copyright holder nor the names of its contributors may
    be used to endorse or promote products derived from this software without specific
    prior written permission.

    THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
    ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
    WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.
    IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT,
    INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT
    NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
    PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY,
    WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
    ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
    POSSIBILITY OF SUCH DAMAGE.
*/

#import "FSEventsTask.h"

NSString * const FSEventKeyPath        = @"path";
NSString * const FSEventKeyType        = @"eventType";
NSString * const FSEventKeyFlags       = @"eventFlags";
NSString * const FSEventKeyTimestamp   = @"timestamp";
NSString * const FSEventKeyIsFile      = @"isFile";
NSString * const FSEventKeyIsDirectory = @"isDirectory";
NSString * const FSEventKeyIsSymlink   = @"isSymlink";

static NSString *eventTypeStringForFlags(FSEventStreamEventFlags flags) {
    if (flags & kFSEventStreamEventFlagItemCreated)      return @"Created";
    if (flags & kFSEventStreamEventFlagItemRemoved)      return @"Deleted";
    if (flags & kFSEventStreamEventFlagItemRenamed)      return @"Renamed";
    if (flags & kFSEventStreamEventFlagItemModified)     return @"Modified";
    if (flags & kFSEventStreamEventFlagItemChangeOwner)  return @"OwnerChanged";
    if (flags & kFSEventStreamEventFlagItemXattrMod)     return @"AttributeChanged";
    return @"Other";
}

static void fsEventsCallback(ConstFSEventStreamRef streamRef,
                              void *clientCallBackInfo,
                              size_t numEvents,
                              void *eventPaths,
                              const FSEventStreamEventFlags eventFlags[],
                              const FSEventStreamEventId eventIds[]) {
    FSEventsTask *task = (__bridge FSEventsTask *)clientCallBackInfo;
    NSArray *paths = (__bridge NSArray *)eventPaths;
    NSDate *now = [NSDate date];

    NSMutableArray<NSDictionary *> *events = [NSMutableArray arrayWithCapacity:numEvents];
    for (size_t i = 0; i < numEvents; i++) {
        FSEventStreamEventFlags flags = eventFlags[i];

        // Skip meta-events (root changed, history done, etc.)
        if (flags & kFSEventStreamEventFlagHistoryDone ||
            flags & kFSEventStreamEventFlagRootChanged ||
            flags & kFSEventStreamEventFlagMount ||
            flags & kFSEventStreamEventFlagUnmount) {
            continue;
        }

        [events addObject:@{
            FSEventKeyPath:        paths[i],
            FSEventKeyType:        eventTypeStringForFlags(flags),
            FSEventKeyFlags:       @(flags),
            FSEventKeyTimestamp:   now,
            FSEventKeyIsFile:      @((flags & kFSEventStreamEventFlagItemIsFile) != 0),
            FSEventKeyIsDirectory: @((flags & kFSEventStreamEventFlagItemIsDir) != 0),
            FSEventKeyIsSymlink:   @((flags & kFSEventStreamEventFlagItemIsSymlink) != 0),
        }];
    }

    if ([events count] == 0) return;

    id<FSEventsTaskDelegate> delegate = [task delegate];
    if (!delegate) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate fsEventsTask:task didReceiveEvents:events];
    });
}

@implementation FSEventsTask {
    FSEventStreamRef _stream;
    dispatch_queue_t _queue;
    NSArray<NSString *> *_watchedPaths;
}

@synthesize isWatching = _isWatching;

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("org.sveinbjorn.sloth.fsevents", DISPATCH_QUEUE_SERIAL);
        _watchedPaths = @[];
    }
    return self;
}

- (NSArray<NSString *> *)watchedPaths {
    return _watchedPaths;
}

- (void)startWatchingPaths:(NSArray<NSString *> *)paths {
    [self stopWatching];

    if ([paths count] == 0) return;

    _watchedPaths = [paths copy];

    FSEventStreamContext ctx = {0, (__bridge void *)self, NULL, NULL, NULL};
    FSEventStreamCreateFlags flags = kFSEventStreamCreateFlagFileEvents |
                                     kFSEventStreamCreateFlagNoDefer    |
                                     kFSEventStreamCreateFlagUseCFTypes;

    _stream = FSEventStreamCreate(NULL,
                                  &fsEventsCallback,
                                  &ctx,
                                  (__bridge CFArrayRef)paths,
                                  kFSEventStreamEventIdSinceNow,
                                  0.25,   // 250ms latency
                                  flags);
    if (!_stream) return;

    FSEventStreamSetDispatchQueue(_stream, _queue);
    FSEventStreamStart(_stream);
    _isWatching = YES;
}

- (void)stopWatching {
    if (_stream) {
        FSEventStreamStop(_stream);
        FSEventStreamInvalidate(_stream);
        FSEventStreamRelease(_stream);
        _stream = NULL;
    }
    _isWatching = NO;
    _watchedPaths = @[];
}

- (void)dealloc {
    [self stopWatching];
}

@end
