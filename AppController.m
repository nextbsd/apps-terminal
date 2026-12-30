/*
 * Standalone GNUstep Terminal. GPL-2.0-or-later; see COPYING.
 * Font-panel responder integration follows Ycode AppController:
 * Copyright (C) 2025 Free Software Foundation; author Gregory Casamento.
 */
#import "AppController.h"
#import "TerminalView.h"
#import "TerminalPreferences.h"

/* Font actions travel through the main window responder chain. */
@interface TerminalFontButton : NSButton
@end
@implementation TerminalFontButton
- (BOOL)acceptsFirstResponder
{
  return YES;
}

- (void)changeFont:(id)sender
{
  [(AppController *)[self target] changeFont:sender];
}
@end

@interface TerminalPreferencesPanel : NSPanel
@end
@implementation TerminalPreferencesPanel
- (BOOL)canBecomeMainWindow
{
  return YES;
}
@end

static void
add_item (NSMenu *menu, NSString *title, SEL action, NSString *key, id target)
{
  NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                action:action
                                         keyEquivalent:key];
  [item setTarget:target];
  [menu addItem:item];
  RELEASE (item);
}

/* The Preferences window's layout (nextbsd/nextbsd#871), in the sizes
   the theme draws controls at (nextbsd-theme AppearanceMetrics.h). */
#define TPMargin 24.0      /* METRICS_CONTENT_SIDE_MARGIN */
#define TPTopMargin 15.0   /* METRICS_CONTENT_TOP_MARGIN */
#define TPBottomMargin 20.0 /* METRICS_CONTENT_BOTTOM_MARGIN */
#define TPLabelGap 8.0     /* METRICS_SPACE_8: a control and its label */
#define TPStackGap 16.0    /* METRICS_SPACE_16: two controls stacked */
#define TPGroupGap 20.0    /* METRICS_SPACE_20: two groups */
#define TPColumnGap 24.0   /* METRICS_SPACE_24 */
#define TPButtonGap 12.0   /* METRICS_BUTTON_VERT_INTERSPACE */
#define TPFieldHeight 22.0 /* METRICS_TEXT_INPUT_FIELD_HEIGHT */
#define TPButtonHeight 20.0 /* METRICS_BUTTON_HEIGHT */
#define TPCheckHeight 18.0 /* METRICS_RADIO_BUTTON_SIZE */
#define TPCheckSpacing 20.0 /* METRICS_RADIO_BUTTON_LINE_SPACING */
#define TPWellHeight 30.0
#define TPProfileWidth 210.0
#define TPSettingsWidth 440.0
#define TPLabelWidth 190.0 /* a label and the control after it */
#define TPSliderLabelWidth 230.0
#define TPWidth (TPMargin + TPProfileWidth + TPColumnGap + TPSettingsWidth \
                 + TPMargin)
#define TPHeight 667.0

/* A frame given by its distance from the top of the window. */
static NSRect
tp_rect (CGFloat x, CGFloat top, CGFloat width, CGFloat height)
{
  return NSMakeRect (x, TPHeight - top - height, width, height);
}

static NSTextField *
label (NSView *view, NSString *text, NSRect frame)
{
  NSTextField *field = AUTORELEASE (
      [[NSTextField alloc] initWithFrame:frame]);
  [field setStringValue:text];
  [field setEditable:NO];
  [field setSelectable:NO];
  [field setBezeled:NO];
  [field setBordered:NO];
  [field setDrawsBackground:NO];
  [view addSubview:field];
  return field;
}

@interface AppController (ProfileWindows)
- (TerminalView *)openDirectory:(NSString *)directory
                        profile:(NSString *)profile;
@end

@implementation AppController
- (id)init
{
  if ((self = [super init]))
    _windows = [NSMutableArray new];
  return self;
}

- (void)dealloc
{
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  RELEASE (_windows);
  RELEASE (_preferences);
  [super dealloc];
}

- (void)buildMenus
{
  NSMenu *main = AUTORELEASE ([[NSMenu alloc] initWithTitle:NSLocalizedString(@"Terminal", nil)]);
  add_item (main, NSLocalizedString(@"About Terminal", nil), @selector (orderFrontStandardAboutPanel:),
            @"", NSApp);
  add_item (main, NSLocalizedString(@"Preferences…", nil), @selector (showPreferences:), @",", self);
  NSMenu *session = AUTORELEASE ([[NSMenu alloc] initWithTitle:NSLocalizedString(@"Session", nil)]);
  add_item (main, NSLocalizedString(@"Session", nil), NULL, @"", nil);
  [main setSubmenu:session forItem:[main itemWithTitle:NSLocalizedString(@"Session", nil)]];
  add_item (session, NSLocalizedString(@"New Terminal", nil), @selector (newTerminal:), @"n", self);
  add_item (session, NSLocalizedString(@"New Terminal in Directory…", nil),
            @selector (newTerminalInDirectory:), @"o", self);
  add_item (session, NSLocalizedString(@"Close Terminal", nil), @selector (toggleTerminal:), @"t",
            self);
  add_item (session, NSLocalizedString(@"Restart Shell", nil), @selector (restart:), @"", nil);
  add_item (session, NSLocalizedString(@"Close Session", nil), @selector (performClose:), @"w", nil);
  NSMenu *edit = AUTORELEASE ([[NSMenu alloc] initWithTitle:NSLocalizedString(@"Edit", nil)]);
  add_item (main, NSLocalizedString(@"Edit", nil), NULL, @"", nil);
  [main setSubmenu:edit forItem:[main itemWithTitle:NSLocalizedString(@"Edit", nil)]];
  add_item (edit, NSLocalizedString(@"Copy", nil), @selector (copy:), @"c", nil);
  add_item (edit, NSLocalizedString(@"Paste", nil), @selector (paste:), @"v", nil);
  add_item (edit, NSLocalizedString(@"Select All", nil), @selector (selectAll:), @"a", nil);
  NSMenu *window = AUTORELEASE ([[NSMenu alloc] initWithTitle:NSLocalizedString(@"Window", nil)]);
  add_item (main, NSLocalizedString(@"Window", nil), NULL, @"", nil);
  [main setSubmenu:window forItem:[main itemWithTitle:NSLocalizedString(@"Window", nil)]];
  add_item (window, NSLocalizedString(@"Minimize", nil), @selector (performMiniaturize:), @"m", nil);
  [NSApp setWindowsMenu:window];
  add_item (main, NSLocalizedString(@"Hide Terminal", nil), @selector (hide:), @"h", NSApp);
  add_item (main, NSLocalizedString(@"Quit", nil), @selector (terminate:), @"q", NSApp);
  [NSApp setMainMenu:main];
  /* GNUstep uses the process name for the menu window when installing it. */
  [[main window] setTitle:NSLocalizedString(@"Terminal", nil)];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
  [self buildMenus];
  NSArray *args = [[NSProcessInfo processInfo] arguments];
  NSUInteger index = [args indexOfObject:@"--directory"];
  NSString *directory = index != NSNotFound && index + 1 < [args count]
                            ? [args objectAtIndex:index + 1]
                            : NSHomeDirectory ();
  [self openDirectory:directory];
}

- (TerminalView *)openDirectory:(NSString *)directory
{
  return [self openDirectory:directory
                     profile:[TerminalPreferences defaultProfileName]];
}

- (TerminalView *)openDirectory:(NSString *)directory
                        profile:(NSString *)profile
{
  TerminalPreferences *preferences
      = AUTORELEASE ([[TerminalPreferences alloc] initWithProfileName:profile]);
  NSWindow *window = [[NSWindow alloc]
      initWithContentRect:NSMakeRect (100, 100, 100, 100)
                styleMask:NSTitledWindowMask | NSClosableWindowMask
                          | NSMiniaturizableWindowMask | NSResizableWindowMask
                  backing:NSBackingStoreBuffered
                    defer:NO];
  [window setReleasedWhenClosed:NO];
  [window setMinSize:NSMakeSize (240, 140)];
  [window setTitle:[NSString stringWithFormat:NSLocalizedString(@"Terminal — %@", nil), directory]];
  TerminalView *terminal =
      [[TerminalView alloc] initWithFrame:[[window contentView] bounds]];
  [terminal setProfileName:profile];
  [window setContentView:terminal];
  [window setContentSize:[terminal
                             contentSizeForColumns:[preferences terminalColumns]
                                              rows:[preferences terminalRows]]];
  RELEASE (terminal);
  [window setDelegate:self];
  [_windows addObject:window];
  _lastTerminalWindow = window;
  RELEASE (window);
  [window makeKeyAndOrderFront:nil];
  [window makeFirstResponder:terminal];
  NSError *error = nil;
  if (![terminal startInDirectory:directory error:&error])
    {
      [[NSAlert alertWithError:error] runModal];
      [window close];
      return nil;
    }
  return terminal;
}

- (void)newTerminal:(id)sender
{
  [self openDirectory:NSHomeDirectory ()];
}

- (void)windowDidBecomeMain:(NSNotification *)notification
{
  if ([_windows containsObject:[notification object]])
    _lastTerminalWindow = [notification object];
}

- (void)toggleTerminal:(id)sender
{
  if (!_lastTerminalWindow)
    [self newTerminal:sender];
  else if ([_lastTerminalWindow isVisible])
    [_lastTerminalWindow orderOut:sender];
  else
    {
      [_lastTerminalWindow makeKeyAndOrderFront:sender];
      [_lastTerminalWindow
          makeFirstResponder:[_lastTerminalWindow contentView]];
    }
  if ([sender isKindOfClass:[NSMenuItem class]])
    [self validateMenuItem:sender];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
  if ([item action] == @selector (toggleTerminal:))
    [item setTitle:[_lastTerminalWindow isVisible] ? NSLocalizedString(@"Close Terminal", nil)
                                                   : NSLocalizedString(@"Open Terminal", nil)];
  return YES;
}

- (void)newTerminalInDirectory:(id)sender
{
  NSOpenPanel *panel = [NSOpenPanel openPanel];
  [panel setCanChooseFiles:NO];
  [panel setCanChooseDirectories:YES];
  [panel setAllowsMultipleSelection:NO];
  [panel setTitle:NSLocalizedString(@"Choose Working Directory", nil)];
  if ([panel runModal] == NSOKButton)
    [self openDirectory:[panel filename]];
}

- (BOOL)windowShouldClose:(id)window
{
  if (![_windows containsObject:window]
      || ![(TerminalView *)[window contentView] requiresCloseConfirmation])
    return YES;
  return NSRunAlertPanel (NSLocalizedString(@"Close terminal session?", nil),
                          NSLocalizedString(@"Processes are still running in this terminal. "
                           @"Closing the session will terminate them.", nil),
                          NSLocalizedString(@"Cancel", nil), NSLocalizedString(@"Close Session", nil), nil) == NSAlertAlternateReturn;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender
{
  NSEnumerator *enumerator = [_windows objectEnumerator];
  NSWindow *window;
  while ((window = [enumerator nextObject]))
    if ([(TerminalView *)[window contentView] requiresCloseConfirmation])
      return NSRunAlertPanel (NSLocalizedString(@"Quit Terminal?", nil),
                              NSLocalizedString(@"Processes are still running in a terminal. "
                               @"Quitting will terminate all sessions.", nil),
                              NSLocalizedString(@"Cancel", nil), NSLocalizedString(@"Quit", nil), nil) == NSAlertAlternateReturn
                 ? NSTerminateNow : NSTerminateCancel;
  return NSTerminateNow;
}

- (void)windowWillClose:(NSNotification *)notification
{
  NSWindow *window = [notification object];
  if ([_windows containsObject:window])
    {
      [(TerminalView *)[window contentView] stop];
      AUTORELEASE (RETAIN (window));
      [_windows removeObject:window];
      if (_lastTerminalWindow == window)
        _lastTerminalWindow = [_windows lastObject];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
  NSEnumerator *enumerator = [_windows objectEnumerator];
  NSWindow *window;
  while ((window = [enumerator nextObject]))
    [(TerminalView *)[window contentView] stop];
  [TerminalView waitForChildCleanup];
}

- (void)refreshPreferences
{
  [_profiles removeAllItems];
  [_profiles addItemsWithTitles:[TerminalPreferences profileNames]];
  [_profiles selectItemWithTitle:[TerminalPreferences selectedProfileName]];
  [_profileName setStringValue:[TerminalPreferences selectedProfileName]];
  BOOL builtIn = [[TerminalPreferences selectedProfileName] isEqual:@"Default"];
  [_renameProfile setEnabled:!builtIn];
  [_deleteProfile setEnabled:!builtIn];
  [_defaultProfile
      setEnabled:![[TerminalPreferences selectedProfileName]
                     isEqual:[TerminalPreferences defaultProfileName]]];
  [_profileStatus
      setStringValue:[NSString stringWithFormat:NSLocalizedString(@"New windows use: %@", nil),
                                                [TerminalPreferences
                                                    defaultProfileName]]];
  [_fontButton
      setTitle:[NSString stringWithFormat:NSLocalizedString(@"%@ %.0f pt…", nil),
                                          [[TerminalPreferences terminalFont]
                                              displayName],
                                          [[TerminalPreferences terminalFont]
                                              pointSize]]];
  [_foreground setColor:[TerminalPreferences terminalForegroundColor]];
  [_background setColor:[TerminalPreferences terminalBackgroundColor]];
  [_transparencyEnabled setState:[TerminalPreferences terminalTransparencyEnabled]];
  [_transparency setEnabled:[TerminalPreferences terminalTransparencyEnabled]];
  [_transparency setDoubleValue:[TerminalPreferences terminalTransparency]];
  [_transparencySampleOnMoveOnly setState:[TerminalPreferences terminalTransparencySampleOnMoveOnly]];
  [_transparencySampleOnMoveOnly setEnabled:[TerminalPreferences terminalTransparencyEnabled]];
  [_transparencySampleInterval setEnabled:[TerminalPreferences terminalTransparencyEnabled]
      && ![TerminalPreferences terminalTransparencySampleOnMoveOnly]];
  [_transparencySampleInterval setDoubleValue:[TerminalPreferences terminalTransparencySampleInterval]];
  [_transparencySampleIntervalLabel setStringValue:[NSString
      stringWithFormat:NSLocalizedString(@"Sample interval: %.0f seconds", nil),
                       [TerminalPreferences terminalTransparencySampleInterval]]];
  [_cursor setColor:[TerminalPreferences terminalCursorColor]];
  [_shape selectItemAtIndex:[TerminalPreferences terminalCursorShape]];
  [_columns setIntegerValue:[TerminalPreferences terminalColumns]];
  [_rows setIntegerValue:[TerminalPreferences terminalRows]];
  [_history setIntegerValue:[TerminalPreferences terminalScrollbackLines]];
  [_bell setState:[TerminalPreferences terminalAudibleBell]];
  [_blink setState:[TerminalPreferences terminalCursorBlink]];
  [_closeOnExit setState:[TerminalPreferences terminalCloseOnExit]];
  [_confirmClose setState:[TerminalPreferences terminalConfirmClose]];
  [_showProcess setState:[TerminalPreferences terminalShowProcess]];
}

- (void)showPreferences:(id)sender
{
  if (!_preferences)
    {
      _preferences = [[TerminalPreferencesPanel alloc]
          initWithContentRect:NSMakeRect (180, 180, TPWidth, TPHeight)
                    styleMask:NSTitledWindowMask | NSClosableWindowMask
                      backing:NSBackingStoreBuffered
                        defer:NO];
      [_preferences setTitle:NSLocalizedString(@"Terminal Preferences", nil)];
      [_preferences setReleasedWhenClosed:NO];
      NSView *view = [_preferences contentView];
      /* Two columns: profiles on the left, the selected profile's
         settings on the right. "top" runs down each column. */
      CGFloat left = TPMargin;
      CGFloat right = TPMargin + TPProfileWidth + TPColumnGap;
      CGFloat control = right + TPLabelWidth;
      CGFloat top = TPTopMargin;
      int i;

      /* Transparency. */
      _transparencyEnabled = AUTORELEASE ([[NSButton alloc]
          initWithFrame:tp_rect (right, top, TPSettingsWidth, TPCheckHeight)]);
      [_transparencyEnabled setTitle:NSLocalizedString(@"Enable transparency", nil)];
      [_transparencyEnabled setButtonType:NSSwitchButton];
      [_transparencyEnabled setTarget:self];
      [_transparencyEnabled setAction:@selector (toggleTransparency:)];
      [_transparencyEnabled setToolTip:NSLocalizedString(@"Turn off to stop all background sampling; the amount is preserved.", nil)];
      [view addSubview:_transparencyEnabled];
      top += TPCheckSpacing;
      _transparencySampleOnMoveOnly = AUTORELEASE ([[NSButton alloc]
          initWithFrame:tp_rect (right, top, TPSettingsWidth, TPCheckHeight)]);
      [_transparencySampleOnMoveOnly setTitle:NSLocalizedString(@"Sample only when window moves", nil)];
      [_transparencySampleOnMoveOnly setButtonType:NSSwitchButton];
      [_transparencySampleOnMoveOnly setTarget:self];
      [_transparencySampleOnMoveOnly setAction:@selector (toggleTransparencySampleOnMoveOnly:)];
      [view addSubview:_transparencySampleOnMoveOnly];
      top += TPCheckHeight + TPStackGap;
      label (view, NSLocalizedString(@"Background transparency", nil),
             tp_rect (right, top, TPSliderLabelWidth - TPLabelGap, TPFieldHeight));
      _transparency = AUTORELEASE ([[NSSlider alloc]
          initWithFrame:tp_rect (right + TPSliderLabelWidth, top,
                                 TPSettingsWidth - TPSliderLabelWidth,
                                 TPFieldHeight)]);
      [_transparency setMinValue:0];
      [_transparency setMaxValue:1];
      [_transparency setContinuous:NO];
      [_transparency setTarget:self];
      [_transparency setAction:@selector (changeTransparency:)];
      [_transparency setToolTip:NSLocalizedString(@"Left: solid background. Right: sampled background with opaque text.", nil)];
      [view addSubview:_transparency];
      top += TPFieldHeight + TPStackGap;
      _transparencySampleIntervalLabel = label (view, @"",
          tp_rect (right, top, TPSliderLabelWidth - TPLabelGap, TPFieldHeight));
      _transparencySampleInterval = AUTORELEASE ([[NSSlider alloc]
          initWithFrame:tp_rect (right + TPSliderLabelWidth, top,
                                 TPSettingsWidth - TPSliderLabelWidth,
                                 TPFieldHeight)]);
      [_transparencySampleInterval setMinValue:1];
      [_transparencySampleInterval setMaxValue:10];
      [_transparencySampleInterval setNumberOfTickMarks:10];
      [_transparencySampleInterval setAllowsTickMarkValuesOnly:YES];
      [_transparencySampleInterval setContinuous:YES];
      [_transparencySampleInterval setTarget:self];
      [_transparencySampleInterval setAction:@selector (changeTransparencySampleInterval:)];
      [_transparencySampleInterval setToolTip:NSLocalizedString(@"Seconds between background samples: 1–10 (default 5).", nil)];
      [view addSubview:_transparencySampleInterval];
      top += TPFieldHeight + TPGroupGap;

      /* Sessions. */
      NSButton **sessionChecks[] = { &_confirmClose, &_showProcess,
                                     &_closeOnExit };
      NSString *sessionTitles[] = { NSLocalizedString(@"Confirm closing sessions with running jobs", nil),
                                    NSLocalizedString(@"Show running process in window title", nil),
                                    NSLocalizedString(@"Close terminal session when process exits", nil) };
      for (i = 0; i < 3; i++)
        {
          NSButton *button = AUTORELEASE ([[NSButton alloc]
              initWithFrame:tp_rect (right, top, TPSettingsWidth,
                                     TPCheckHeight)]);
          *sessionChecks[i] = button;
          [button setTitle:sessionTitles[i]];
          [button setButtonType:NSSwitchButton];
          [button setTarget:self];
          [button setAction:@selector (changeSettings:)];
          [view addSubview:button];
          top += i < 2 ? TPCheckSpacing : TPCheckHeight;
        }
      top += TPGroupGap;

      /* Font, colours, cursor and history. */
      label (view, NSLocalizedString(@"Fixed-pitch font (6–72 pt)", nil),
             tp_rect (right, top, TPLabelWidth - TPLabelGap, TPFieldHeight));
      _fontButton = AUTORELEASE ([[TerminalFontButton alloc]
          initWithFrame:tp_rect (control, top + 1,
                                 TPSettingsWidth - TPLabelWidth,
                                 TPButtonHeight)]);
      [_fontButton setTarget:self];
      [_fontButton setAction:@selector (chooseFont:)];
      [view addSubview:_fontButton];
      top += TPFieldHeight + TPStackGap;
      NSString *names[] = { NSLocalizedString(@"Foreground", nil), NSLocalizedString(@"Background", nil), NSLocalizedString(@"Cursor color", nil) };
      NSColorWell **wells[] = { &_foreground, &_background, &_cursor };
      for (i = 0; i < 3; i++)
        {
          label (view, names[i],
                 tp_rect (right, top + (TPWellHeight - TPFieldHeight) / 2,
                          TPLabelWidth - TPLabelGap, TPFieldHeight));
          *wells[i] = AUTORELEASE ([[NSColorWell alloc]
              initWithFrame:tp_rect (control, top, 75, TPWellHeight)]);
          [*wells[i] setTarget:self];
          [*wells[i] setAction:@selector (changeColors:)];
          [view addSubview:*wells[i]];
          top += TPWellHeight + TPStackGap;
        }
      label (view, NSLocalizedString(@"Cursor shape", nil),
             tp_rect (right, top, TPLabelWidth - TPLabelGap, TPFieldHeight));
      _shape = AUTORELEASE ([[NSPopUpButton alloc]
          initWithFrame:tp_rect (control, top, TPSettingsWidth - TPLabelWidth,
                                 TPFieldHeight)]);
      [_shape
          addItemsWithTitles:[NSArray arrayWithObjects:NSLocalizedString(@"Program controlled", nil),
                                                       NSLocalizedString(@"Filled block", nil),
                                                       NSLocalizedString(@"Outline block", nil),
                                                       NSLocalizedString(@"Vertical line", nil),
                                                       NSLocalizedString(@"Underline", nil), nil]];
      [_shape setTarget:self];
      [_shape setAction:@selector (changeSettings:)];
      [view addSubview:_shape];
      top += TPFieldHeight + TPStackGap;
      label (view, NSLocalizedString(@"History lines (0–50,000)", nil),
             tp_rect (right, top, TPLabelWidth - TPLabelGap, TPFieldHeight));
      _history = AUTORELEASE ([[NSTextField alloc]
          initWithFrame:tp_rect (control, top, 120, TPFieldHeight)]);
      [_history setTarget:self];
      [_history setAction:@selector (changeSettings:)];
      [_history setDelegate:(id)self];
      [view addSubview:_history];
      top += TPFieldHeight + TPStackGap;
      _bell = AUTORELEASE ([[NSButton alloc]
          initWithFrame:tp_rect (right, top, TPLabelWidth, TPCheckHeight)]);
      _blink = AUTORELEASE ([[NSButton alloc]
          initWithFrame:tp_rect (right + 210, top, 220, TPCheckHeight)]);
      [_bell setTitle:NSLocalizedString(@"Audible bell", nil)];
      [_blink setTitle:NSLocalizedString(@"Blink active cursor", nil)];
      NSArray *checks = [NSArray arrayWithObjects:_bell, _blink, nil];
      for (i = 0; i < 2; i++)
        {
          NSButton *button = [checks objectAtIndex:i];
          [button setButtonType:NSSwitchButton];
          [button setTarget:self];
          [button setAction:@selector (changeSettings:)];
          [view addSubview:button];
        }
      top += TPCheckHeight + TPGroupGap;

      /* New window size. */
      label (view, NSLocalizedString(@"New window size (characters)", nil),
             tp_rect (right, top, 300, TPFieldHeight));
      top += TPFieldHeight + TPLabelGap;
      label (view, NSLocalizedString(@"Columns (2–1,000)", nil),
             tp_rect (right, top, TPLabelWidth - TPLabelGap, TPFieldHeight));
      _columns = AUTORELEASE ([[NSTextField alloc]
          initWithFrame:tp_rect (control, top, 120, TPFieldHeight)]);
      top += TPFieldHeight + TPStackGap;
      label (view, NSLocalizedString(@"Rows (2–1,000)", nil),
             tp_rect (right, top, TPLabelWidth - TPLabelGap, TPFieldHeight));
      _rows = AUTORELEASE ([[NSTextField alloc]
          initWithFrame:tp_rect (control, top, 120, TPFieldHeight)]);
      {
        NSEnumerator *enumerator =
            [[NSArray arrayWithObjects:_columns, _rows, nil] objectEnumerator];
        NSTextField *field;
        while ((field = [enumerator nextObject]) != nil)
          {
            [field setTarget:self];
            [field setAction:@selector (changeDimensions:)];
            [field setDelegate:(id)self];
            [view addSubview:field];
          }
      }
      NSButton *reset = AUTORELEASE ([[NSButton alloc]
          initWithFrame:NSMakeRect (TPWidth - TPMargin - 170, TPBottomMargin,
                                    170, TPButtonHeight)]);
      [reset setTitle:NSLocalizedString(@"Restore Defaults", nil)];
      [reset setTarget:self];
      [reset setAction:@selector (restoreDefaults:)];
      [view addSubview:reset];

      /* Profiles. */
      top = TPTopMargin;
      label (view, NSLocalizedString(@"Profiles", nil),
             tp_rect (left, top, TPProfileWidth, TPFieldHeight));
      top += TPFieldHeight + TPLabelGap;
      _profiles = AUTORELEASE ([[NSPopUpButton alloc]
          initWithFrame:tp_rect (left, top, TPProfileWidth, TPFieldHeight)]);
      [_profiles setTarget:self];
      [_profiles setAction:@selector (selectProfile:)];
      [view addSubview:_profiles];
      top += TPFieldHeight + TPStackGap;
      _profileName = AUTORELEASE ([[NSTextField alloc]
          initWithFrame:tp_rect (left, top, TPProfileWidth, TPFieldHeight)]);
      [_profileName
          setToolTip:NSLocalizedString(@"Enter a unique name, then choose Save Copy or Rename.", nil)];
      [view addSubview:_profileName];
      top += TPFieldHeight + TPStackGap;
      NSArray *titles =
          [NSArray arrayWithObjects:NSLocalizedString(@"Save Copy…", nil), NSLocalizedString(@"Rename", nil), NSLocalizedString(@"Delete…", nil),
                                    NSLocalizedString(@"Use as Default", nil), NSLocalizedString(@"Open New Terminal", nil),
                                    NSLocalizedString(@"Apply to Current Terminal", nil), nil];
      SEL actions[] = {
        @selector (saveProfileCopy:),        @selector (renameProfile:),
        @selector (deleteProfile:),          @selector (makeDefaultProfile:),
        @selector (newTerminalWithProfile:), @selector (applyProfile:)
      };
      for (i = 0; i < 6; i++)
        {
          NSButton *button = AUTORELEASE ([[NSButton alloc]
              initWithFrame:tp_rect (left, top, TPProfileWidth,
                                     TPButtonHeight)]);
          [button setTitle:[titles objectAtIndex:i]];
          [button setTarget:self];
          [button setAction:actions[i]];
          [view addSubview:button];
          if (i == 1)
            _renameProfile = button;
          if (i == 2)
            _deleteProfile = button;
          if (i == 3)
            _defaultProfile = button;
          top += TPButtonHeight + (i < 5 ? TPButtonGap : TPStackGap);
        }
      _profileStatus = label (view, @"",
                              tp_rect (left, top, TPProfileWidth, 50));
      top += 50 + TPStackGap;
      label (view, NSLocalizedString(@"Enter a name above to Save Copy. Edits save automatically.", nil),
             tp_rect (left, top, TPProfileWidth, 55));
    }
  [self refreshPreferences];
  [_preferences makeKeyAndOrderFront:nil];
}

- (void)selectProfile:(id)sender
{
  [_preferences makeFirstResponder:nil];
  [TerminalPreferences selectProfile:[_profiles titleOfSelectedItem]];
  [self refreshPreferences];
}

- (void)profileNameError
{
  NSRunAlertPanel (NSLocalizedString(@"Profile Name", nil),
                   NSLocalizedString(@"Enter a unique name (1–80 characters) in the name field, "
                   @"without leading or trailing spaces.", nil),
                   @"OK", nil, nil);
}

- (void)saveProfileCopy:(id)sender
{
  [_preferences makeFirstResponder:nil];
  if (![TerminalPreferences
          duplicateSelectedProfileWithName:[_profileName stringValue]])
    {
      [self profileNameError];
      return;
    }
  [self refreshPreferences];
}

- (void)renameProfile:(id)sender
{
  [_preferences makeFirstResponder:nil];
  if (![TerminalPreferences renameSelectedProfile:[_profileName stringValue]])
    {
      [self profileNameError];
      return;
    }
  [self refreshPreferences];
}

- (void)deleteProfile:(id)sender
{
  NSString *name = [TerminalPreferences selectedProfileName];
  if ([name isEqual:@"Default"])
    return;
  if (NSRunAlertPanel (
          NSLocalizedString(@"Delete Profile", nil),
          NSLocalizedString(@"Delete “%@”? Terminals using it will switch to Default.", nil), NSLocalizedString(@"Cancel", nil),
          NSLocalizedString(@"Delete", nil), nil, name)
      != NSAlertAlternateReturn)
    return;
  [TerminalPreferences deleteSelectedProfile];
  [self refreshPreferences];
}

- (void)makeDefaultProfile:(id)sender
{
  [TerminalPreferences
      setDefaultProfileName:[TerminalPreferences selectedProfileName]];
  [self refreshPreferences];
}

- (void)newTerminalWithProfile:(id)sender
{
  [_preferences makeFirstResponder:nil];
  [self openDirectory:NSHomeDirectory ()
              profile:[TerminalPreferences selectedProfileName]];
}

- (void)applyProfile:(id)sender
{
  [_preferences makeFirstResponder:nil];
  if (!_lastTerminalWindow)
    {
      NSBeep ();
      return;
    }
  [(TerminalView *)[_lastTerminalWindow contentView]
      setProfileName:[TerminalPreferences selectedProfileName]];
}

- (void)chooseFont:(id)sender
{
  NSFontManager *manager = [NSFontManager sharedFontManager];
  [_preferences makeKeyAndOrderFront:nil];
  [_preferences makeMainWindow];
  [_preferences makeFirstResponder:_fontButton];
  [manager setAction:@selector (changeFont:)];
  [manager setSelectedFont:[TerminalPreferences terminalFont] isMultiple:NO];
  [manager orderFrontFontPanel:sender];
}

- (void)changeFont:(id)sender
{
  NSFont *font = [sender convertFont:[TerminalPreferences terminalFont]];
  if (![TerminalPreferences isTerminalFont:font] || [font pointSize] < 6 ||
      [font pointSize] > 72)
    {
      NSBeep ();
      return;
    }
  [TerminalPreferences setTerminalFont:font];
  [[NSFontManager sharedFontManager] setSelectedFont:font isMultiple:NO];
  [self refreshPreferences];
}

- (void)toggleTransparency:(id)sender
{
  [TerminalPreferences setTerminalTransparencyEnabled:[_transparencyEnabled state] == NSOnState];
  [self refreshPreferences];
}

- (void)changeTransparency:(id)sender
{
  [TerminalPreferences setTerminalTransparency:[_transparency doubleValue]];
}

- (void)toggleTransparencySampleOnMoveOnly:(id)sender
{
  [TerminalPreferences setTerminalTransparencySampleOnMoveOnly:
      [_transparencySampleOnMoveOnly state] == NSOnState];
  [self refreshPreferences];
}

- (void)changeTransparencySampleInterval:(id)sender
{
  [TerminalPreferences setTerminalTransparencySampleInterval:
      [_transparencySampleInterval doubleValue]];
  [self refreshPreferences];
}

- (void)changeColors:(id)sender
{
  [TerminalPreferences setTerminalForegroundColor:[_foreground color]
                                  backgroundColor:[_background color]];
  [TerminalPreferences setTerminalCursorColor:[_cursor color]];
}

- (void)changeSettings:(id)sender
{
  [TerminalPreferences setTerminalCursorShape:[_shape indexOfSelectedItem]];
  NSScanner *scanner = [NSScanner scannerWithString:[_history stringValue]];
  int lines;
  if ([scanner scanInt:&lines] && [scanner isAtEnd] && lines >= 0
      && lines <= 50000)
    [TerminalPreferences setTerminalScrollbackLines:lines];
  else
    {
      NSBeep ();
      [_history setIntegerValue:[TerminalPreferences terminalScrollbackLines]];
    }
  [TerminalPreferences setTerminalAudibleBell:[_bell state] == NSOnState];
  [TerminalPreferences setTerminalCursorBlink:[_blink state] == NSOnState];
  [TerminalPreferences
      setTerminalCloseOnExit:[_closeOnExit state] == NSOnState];
  [TerminalPreferences setTerminalConfirmClose:[_confirmClose state] == NSOnState];
  [TerminalPreferences setTerminalShowProcess:[_showProcess state] == NSOnState];
}

- (void)changeDimensions:(id)sender
{
  int columns, rows;
  NSScanner *columnScanner =
      [NSScanner scannerWithString:[_columns stringValue]];
  NSScanner *rowScanner = [NSScanner scannerWithString:[_rows stringValue]];
  if ([columnScanner scanInt:&columns] && [columnScanner isAtEnd] &&
      [rowScanner scanInt:&rows] && [rowScanner isAtEnd] && columns >= 2
      && columns <= 1000 && rows >= 2 && rows <= 1000)
    [TerminalPreferences setTerminalColumns:columns rows:rows];
  else
    NSBeep ();
  [_columns setIntegerValue:[TerminalPreferences terminalColumns]];
  [_rows setIntegerValue:[TerminalPreferences terminalRows]];
}

- (void)controlTextDidEndEditing:(NSNotification *)notification
{
  if ([notification object] == _columns || [notification object] == _rows)
    [self changeDimensions:[notification object]];
  if ([notification object] == _history)
    [self changeSettings:_history];
}

- (void)restoreDefaults:(id)sender
{
  [TerminalPreferences resetTerminalPreferences];
  [self refreshPreferences];
}
@end
