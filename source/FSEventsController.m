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

#import "FSEventsController.h"
#import "FSEventsTask.h"
#import "Common.h"

static const NSUInteger kMaxEvents = 5000;

static NSString * const kWatchlistDefaultsKey = @"watchlistPaths";
static NSString * const kNotificationIdentifier = @"org.sveinbjorn.sloth.fsevent";

@interface FSEventsController ()
{
    FSEventsTask       *_eventsTask;
    NSMutableArray<NSDictionary *> *_allEvents;     // ring buffer (newest at end)
    NSMutableArray<NSDictionary *> *_filteredEvents;

    // Watchlist: array of {path: NSString, notify: NSNumber}
    NSMutableArray<NSMutableDictionary *> *_watchlist;
    NSSet<NSString *>                     *_notifyPaths; // paths with notify=YES

    BOOL _isPaused;
    NSString *_filterString;

    // UI
    NSTableView   *_tableView;
    NSTableView   *_watchlistTableView;
    NSSearchField *_searchField;
    NSTextField   *_statusLabel;
    NSButton      *_pauseButton;
    NSDateFormatter *_timeFormatter;
}
@end

@implementation FSEventsController

- (instancetype)init {
    NSRect frame = NSMakeRect(0, 0, 900, 580);
    NSWindowStyleMask style = NSWindowStyleMaskTitled     |
                              NSWindowStyleMaskClosable   |
                              NSWindowStyleMaskResizable  |
                              NSWindowStyleMaskMiniaturizable;
    NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                styleMask:style
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    [win setTitle:@"Activity Log"];
    [win setMinSize:NSMakeSize(600, 300)];
    [win center];

    if ((self = [super initWithWindow:win])) {
        _allEvents      = [NSMutableArray new];
        _filteredEvents = [NSMutableArray new];
        _watchlist      = [NSMutableArray new];
        _notifyPaths    = [NSSet new];
        _eventsTask     = [FSEventsTask new];
        _eventsTask.delegate = self;

        _timeFormatter = [NSDateFormatter new];
        [_timeFormatter setDateFormat:@"HH:mm:ss.SSS"];

        [self loadWatchlistFromDefaults];
        [self buildUI];

        // Request notification permission once
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        center.delegate = self;
        [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
                              completionHandler:^(BOOL granted, NSError *error) {}];
    }
    return self;
}

#pragma mark - Watchlist Persistence

- (void)loadWatchlistFromDefaults {
    NSArray *saved = [DEFAULTS arrayForKey:kWatchlistDefaultsKey];
    [_watchlist removeAllObjects];
    for (NSDictionary *entry in saved) {
        if (![entry[@"path"] isKindOfClass:[NSString class]]) continue;
        NSMutableDictionary *mutable = [entry mutableCopy];
        [_watchlist addObject:mutable];
    }
    [self rebuildNotifySet];
}

- (void)saveWatchlistToDefaults {
    [DEFAULTS setObject:[_watchlist copy] forKey:kWatchlistDefaultsKey];
}

- (void)rebuildNotifySet {
    NSMutableSet *set = [NSMutableSet new];
    for (NSDictionary *entry in _watchlist) {
        if ([entry[@"notify"] boolValue]) {
            [set addObject:entry[@"path"]];
        }
    }
    _notifyPaths = [set copy];
}

- (NSArray<NSString *> *)allWatchedPaths {
    NSMutableArray *paths = [NSMutableArray new];
    for (NSDictionary *entry in _watchlist) {
        [paths addObject:entry[@"path"]];
    }
    return paths;
}

- (void)restartWatching {
    NSArray *paths = [self allWatchedPaths];
    if ([paths count] > 0 && !_isPaused) {
        [_eventsTask startWatchingPaths:paths];
    } else {
        [_eventsTask stopWatching];
    }
    [self updateStatusLabel];
    [_watchlistTableView reloadData];
}

#pragma mark - Public API

- (void)addWatchPath:(NSString *)path {
    for (NSDictionary *entry in _watchlist) {
        if ([entry[@"path"] isEqualToString:path]) return; // already present
    }
    [_watchlist addObject:[@{@"path": path, @"notify": @NO} mutableCopy]];
    [self saveWatchlistToDefaults];
    [self restartWatching];
}

#pragma mark - UI Construction

- (void)buildUI {
    NSView *contentView = [[self window] contentView];

    // ── Top bar: search field + pause + clear buttons ──────────────────────
    _searchField = [[NSSearchField alloc] init];
    [_searchField setPlaceholderString:@"Filter events…"];
    [_searchField setTarget:self];
    [_searchField setAction:@selector(searchFieldChanged:)];
    [_searchField setTranslatesAutoresizingMaskIntoConstraints:NO];
    [contentView addSubview:_searchField];

    _pauseButton = [NSButton buttonWithTitle:@"Pause"
                                      target:self
                                      action:@selector(togglePause:)];
    [_pauseButton setBezelStyle:NSBezelStyleRounded];
    [_pauseButton setTranslatesAutoresizingMaskIntoConstraints:NO];
    [contentView addSubview:_pauseButton];

    NSButton *clearButton = [NSButton buttonWithTitle:@"Clear"
                                               target:self
                                               action:@selector(clearEvents:)];
    [clearButton setBezelStyle:NSBezelStyleRounded];
    [clearButton setTranslatesAutoresizingMaskIntoConstraints:NO];
    [contentView addSubview:clearButton];

    // ── Status label ────────────────────────────────────────────────────────
    _statusLabel = [NSTextField labelWithString:@"No paths watched"];
    [_statusLabel setFont:[NSFont systemFontOfSize:11]];
    [_statusLabel setTextColor:[NSColor secondaryLabelColor]];
    [_statusLabel setTranslatesAutoresizingMaskIntoConstraints:NO];
    [contentView addSubview:_statusLabel];

    // ── Event table (top section) ────────────────────────────────────────────
    _tableView = [[NSTableView alloc] initWithFrame:NSZeroRect];
    [_tableView setDataSource:self];
    [_tableView setDelegate:self];
    [_tableView setUsesAlternatingRowBackgroundColors:YES];
    [_tableView setColumnAutoresizingStyle:NSTableViewLastColumnOnlyAutoresizingStyle];

    NSTableColumn *timeCol  = [[NSTableColumn alloc] initWithIdentifier:@"time"];
    [timeCol setTitle:@"Time"];
    [timeCol setWidth:90];
    [timeCol setMinWidth:70];

    NSTableColumn *typeCol  = [[NSTableColumn alloc] initWithIdentifier:@"type"];
    [typeCol setTitle:@"Event"];
    [typeCol setWidth:100];
    [typeCol setMinWidth:70];

    NSTableColumn *pathCol  = [[NSTableColumn alloc] initWithIdentifier:@"path"];
    [pathCol setTitle:@"Path"];
    [pathCol setMinWidth:100];

    [_tableView addTableColumn:timeCol];
    [_tableView addTableColumn:typeCol];
    [_tableView addTableColumn:pathCol];

    NSScrollView *eventScroll = [[NSScrollView alloc] init];
    [eventScroll setDocumentView:_tableView];
    [eventScroll setHasVerticalScroller:YES];
    [eventScroll setHasHorizontalScroller:NO];
    [eventScroll setTranslatesAutoresizingMaskIntoConstraints:NO];
    [contentView addSubview:eventScroll];

    // ── Watchlist section header ─────────────────────────────────────────────
    NSTextField *watchHeader = [NSTextField labelWithString:@"WATCHED PATHS"];
    [watchHeader setFont:[NSFont boldSystemFontOfSize:10]];
    [watchHeader setTextColor:[NSColor secondaryLabelColor]];
    [watchHeader setTranslatesAutoresizingMaskIntoConstraints:NO];
    [contentView addSubview:watchHeader];

    // ── Add / Remove path buttons ────────────────────────────────────────────
    NSButton *addPathBtn = [NSButton buttonWithTitle:@"+"
                                              target:self
                                              action:@selector(chooseWatchPath:)];
    [addPathBtn setBezelStyle:NSBezelStyleRounded];
    [addPathBtn setTranslatesAutoresizingMaskIntoConstraints:NO];
    [contentView addSubview:addPathBtn];

    NSButton *removePathBtn = [NSButton buttonWithTitle:@"−"
                                                 target:self
                                                 action:@selector(removeWatchPath:)];
    [removePathBtn setBezelStyle:NSBezelStyleRounded];
    [removePathBtn setTranslatesAutoresizingMaskIntoConstraints:NO];
    [contentView addSubview:removePathBtn];

    // ── Watchlist table (bottom section) ─────────────────────────────────────
    _watchlistTableView = [[NSTableView alloc] initWithFrame:NSZeroRect];
    [_watchlistTableView setDataSource:self];
    [_watchlistTableView setDelegate:self];
    [_watchlistTableView setUsesAlternatingRowBackgroundColors:YES];

    NSTableColumn *notifyCol = [[NSTableColumn alloc] initWithIdentifier:@"notify"];
    [notifyCol setTitle:@"Alert"];
    [notifyCol setWidth:40];
    [notifyCol setMinWidth:40];
    [notifyCol setMaxWidth:40];

    NSTableColumn *watchPathCol = [[NSTableColumn alloc] initWithIdentifier:@"watchPath"];
    [watchPathCol setTitle:@"Path"];
    [watchPathCol setMinWidth:100];

    [_watchlistTableView addTableColumn:notifyCol];
    [_watchlistTableView addTableColumn:watchPathCol];
    [_watchlistTableView setColumnAutoresizingStyle:NSTableViewLastColumnOnlyAutoresizingStyle];

    NSScrollView *watchScroll = [[NSScrollView alloc] init];
    [watchScroll setDocumentView:_watchlistTableView];
    [watchScroll setHasVerticalScroller:YES];
    [watchScroll setHasHorizontalScroller:NO];
    [watchScroll setTranslatesAutoresizingMaskIntoConstraints:NO];
    [contentView addSubview:watchScroll];

    // ── Auto Layout ──────────────────────────────────────────────────────────
    NSDictionary *views = @{
        @"search":       _searchField,
        @"pause":        _pauseButton,
        @"clear":        clearButton,
        @"status":       _statusLabel,
        @"eventScroll":  eventScroll,
        @"watchHeader":  watchHeader,
        @"addBtn":       addPathBtn,
        @"removeBtn":    removePathBtn,
        @"watchScroll":  watchScroll,
    };

    for (NSString *key in views) {
        [(NSView *)views[key] setTranslatesAutoresizingMaskIntoConstraints:NO];
    }

    [NSLayoutConstraint activateConstraints:@[
        // Top bar
        [_searchField.topAnchor    constraintEqualToAnchor:contentView.topAnchor    constant:8],
        [_searchField.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor constant:8],
        [_searchField.trailingAnchor constraintEqualToAnchor:_pauseButton.leadingAnchor constant:-8],

        [_pauseButton.topAnchor    constraintEqualToAnchor:_searchField.topAnchor],
        [_pauseButton.trailingAnchor constraintEqualToAnchor:clearButton.leadingAnchor constant:-4],

        [clearButton.topAnchor     constraintEqualToAnchor:_searchField.topAnchor],
        [clearButton.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-8],

        // Status label
        [_statusLabel.topAnchor    constraintEqualToAnchor:_searchField.bottomAnchor constant:4],
        [_statusLabel.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor constant:8],
        [_statusLabel.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-8],

        // Event scroll view (takes ~65% of height)
        [eventScroll.topAnchor     constraintEqualToAnchor:_statusLabel.bottomAnchor constant:4],
        [eventScroll.leadingAnchor  constraintEqualToAnchor:contentView.leadingAnchor],
        [eventScroll.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor],
        [eventScroll.heightAnchor   constraintEqualToAnchor:contentView.heightAnchor
                                                 multiplier:0.6 constant:-50],

        // Watchlist header + buttons
        [watchHeader.topAnchor     constraintEqualToAnchor:eventScroll.bottomAnchor constant:6],
        [watchHeader.leadingAnchor  constraintEqualToAnchor:contentView.leadingAnchor constant:8],

        [addPathBtn.centerYAnchor  constraintEqualToAnchor:watchHeader.centerYAnchor],
        [addPathBtn.trailingAnchor  constraintEqualToAnchor:removePathBtn.leadingAnchor constant:-4],

        [removePathBtn.centerYAnchor constraintEqualToAnchor:watchHeader.centerYAnchor],
        [removePathBtn.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-8],

        // Watchlist scroll view (remaining height)
        [watchScroll.topAnchor     constraintEqualToAnchor:watchHeader.bottomAnchor constant:2],
        [watchScroll.leadingAnchor  constraintEqualToAnchor:contentView.leadingAnchor],
        [watchScroll.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor],
        [watchScroll.bottomAnchor   constraintEqualToAnchor:contentView.bottomAnchor],
    ]];

    [self updateStatusLabel];
}

#pragma mark - Status

- (void)updateStatusLabel {
    NSUInteger count = [_filteredEvents count];
    NSUInteger total = [_allEvents count];
    NSArray *paths = [self allWatchedPaths];
    NSString *watching = [paths count] > 0
        ? [paths componentsJoinedByString:@", "]
        : @"none";

    NSString *label;
    if (total == count) {
        label = [NSString stringWithFormat:@"%lu events  ·  Watching: %@", (unsigned long)count, watching];
    } else {
        label = [NSString stringWithFormat:@"%lu of %lu events  ·  Watching: %@",
                 (unsigned long)count, (unsigned long)total, watching];
    }
    if (_isPaused) label = [@"[Paused]  " stringByAppendingString:label];
    [_statusLabel setStringValue:label];
}

#pragma mark - Actions

- (IBAction)togglePause:(id)sender {
    _isPaused = !_isPaused;
    [_pauseButton setTitle:_isPaused ? @"Resume" : @"Pause"];
    [self restartWatching];
}

- (IBAction)clearEvents:(id)sender {
    [_allEvents removeAllObjects];
    [_filteredEvents removeAllObjects];
    [_tableView reloadData];
    [self updateStatusLabel];
}

- (IBAction)searchFieldChanged:(id)sender {
    _filterString = [[_searchField stringValue] stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceCharacterSet]];
    [self rebuildFilteredEvents];
    [_tableView reloadData];
    [self updateStatusLabel];
}

- (IBAction)chooseWatchPath:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    [panel setCanChooseDirectories:YES];
    [panel setCanChooseFiles:NO];
    [panel setAllowsMultipleSelection:NO];
    [panel setTitle:@"Choose a directory to watch"];
    [panel beginSheetModalForWindow:[self window] completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) return;
        NSString *path = [[panel URL] path];
        if (!path) return;
        [self addWatchPath:path];
    }];
}

- (IBAction)removeWatchPath:(id)sender {
    NSInteger row = [_watchlistTableView selectedRow];
    if (row < 0 || row >= (NSInteger)[_watchlist count]) return;
    [_watchlist removeObjectAtIndex:(NSUInteger)row];
    [self saveWatchlistToDefaults];
    [self rebuildNotifySet];
    [self restartWatching];
}

#pragma mark - FSEventsTaskDelegate

- (void)fsEventsTask:(FSEventsTask *)task didReceiveEvents:(NSArray<NSDictionary *>*)events {
    // Ring buffer: trim oldest events when over capacity
    [_allEvents addObjectsFromArray:events];
    if ([_allEvents count] > kMaxEvents) {
        NSUInteger excess = [_allEvents count] - kMaxEvents;
        [_allEvents removeObjectsInRange:NSMakeRange(0, excess)];
    }

    // Fire notifications for watched paths with notify=YES
    for (NSDictionary *event in events) {
        NSString *path = event[FSEventKeyPath];
        for (NSString *watchedPath in _notifyPaths) {
            if ([path hasPrefix:watchedPath]) {
                [self sendNotificationForEvent:event];
                break;
            }
        }
    }

    [self rebuildFilteredEvents];
    [_tableView reloadData];

    // Auto-scroll to bottom
    NSInteger lastRow = [_filteredEvents count] - 1;
    if (lastRow >= 0) {
        [_tableView scrollRowToVisible:lastRow];
    }
    [self updateStatusLabel];
}

- (void)rebuildFilteredEvents {
    if ([_filterString length] == 0) {
        _filteredEvents = [_allEvents mutableCopy];
        return;
    }
    NSString *lower = [_filterString lowercaseString];
    _filteredEvents = [[_allEvents filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(NSDictionary *event, NSDictionary *bindings) {
            return [[event[FSEventKeyPath] lowercaseString] containsString:lower] ||
                   [[event[FSEventKeyType] lowercaseString] containsString:lower];
        }]] mutableCopy];
}

#pragma mark - Notifications

- (void)sendNotificationForEvent:(NSDictionary *)event {
    NSString *path = event[FSEventKeyPath];
    NSString *type = event[FSEventKeyType];

    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = [NSString stringWithFormat:@"%@: %@", type, [path lastPathComponent]];
    content.body  = path;
    content.sound = [UNNotificationSound defaultSound];

    NSString *identifier = [NSString stringWithFormat:@"%@.%@", kNotificationIdentifier,
                            [[NSUUID UUID] UUIDString]];
    UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:identifier
                                                                      content:content
                                                                      trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:req
                                                           withCompletionHandler:nil];
}

// Show notification even when app is in foreground
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound);
}

#pragma mark - NSTableViewDataSource

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    if (tableView == _tableView) {
        return (NSInteger)[_filteredEvents count];
    }
    return (NSInteger)[_watchlist count];
}

- (nullable id)tableView:(NSTableView *)tableView
objectValueForTableColumn:(nullable NSTableColumn *)tableColumn
                     row:(NSInteger)row {

    if (tableView == _tableView) {
        NSDictionary *event = _filteredEvents[(NSUInteger)row];
        NSString *colId = [tableColumn identifier];
        if ([colId isEqualToString:@"time"]) {
            return [_timeFormatter stringFromDate:event[FSEventKeyTimestamp]];
        }
        if ([colId isEqualToString:@"type"]) {
            return event[FSEventKeyType];
        }
        if ([colId isEqualToString:@"path"]) {
            return event[FSEventKeyPath];
        }
    } else {
        // Watchlist table
        NSDictionary *entry = _watchlist[(NSUInteger)row];
        NSString *colId = [tableColumn identifier];
        if ([colId isEqualToString:@"notify"]) {
            return entry[@"notify"];
        }
        if ([colId isEqualToString:@"watchPath"]) {
            return entry[@"path"];
        }
    }
    return nil;
}

- (void)tableView:(NSTableView *)tableView
   setObjectValue:(nullable id)object
   forTableColumn:(nullable NSTableColumn *)tableColumn
              row:(NSInteger)row {

    if (tableView == _watchlistTableView) {
        NSString *colId = [tableColumn identifier];
        if ([colId isEqualToString:@"notify"] && row < (NSInteger)[_watchlist count]) {
            _watchlist[(NSUInteger)row][@"notify"] = object;
            [self saveWatchlistToDefaults];
            [self rebuildNotifySet];
        }
    }
}

#pragma mark - NSTableViewDelegate

- (NSView *)tableView:(NSTableView *)tableView
   viewForTableColumn:(NSTableColumn *)tableColumn
                  row:(NSInteger)row {

    if (tableView == _watchlistTableView && [[tableColumn identifier] isEqualToString:@"notify"]) {
        NSButton *checkbox = [NSButton checkboxWithTitle:@"" target:self action:@selector(notifyToggled:)];
        NSDictionary *entry = _watchlist[(NSUInteger)row];
        [checkbox setState:[entry[@"notify"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff];
        checkbox.tag = row;
        return checkbox;
    }
    return nil; // use default text cell
}

- (IBAction)notifyToggled:(NSButton *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || row >= (NSInteger)[_watchlist count]) return;
    _watchlist[(NSUInteger)row][@"notify"] = @(sender.state == NSControlStateValueOn);
    [self saveWatchlistToDefaults];
    [self rebuildNotifySet];
}

#pragma mark - NSWindowDelegate

- (void)windowDidBecomeKey:(NSNotification *)notification {
    [self restartWatching];
}

- (void)windowWillClose:(NSNotification *)notification {
    [_eventsTask stopWatching];
}

@end
