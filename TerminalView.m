/*
 * This file is distributed under the GNU General Public License, version 3
 * or later. It comes WITHOUT ANY WARRANTY, including MERCHANTABILITY or
 * FITNESS FOR A PARTICULAR PURPOSE. See <https://www.gnu.org/licenses/>.
 */

/*
   Copyright (C) 2026 Free Software Foundation

   Adapted from Ycode for standalone Terminal. Distributed under the GNU General
   Public License, version 2 or (at your option) any later version.
   See COPYING for details. There is no warranty.
*/

#ifndef _XOPEN_SOURCE
#define _XOPEN_SOURCE 600
#endif
#import "TerminalView.h"
#import <AppKit/NSInterfaceStyle.h>
#import "TerminalPreferences.h"
#import "TerminalWallpaper.h"
#include "TerminalProcess.h"
#import <GNUstepGUI/GSTheme.h>
/* libs-gui's current display server (GSDisplayServer.h is X11-only
   here). */
@class GSDisplayServer;
APPKIT_EXPORT GSDisplayServer *GSCurrentServer (void);
#ifdef TERMINAL_X11_RESIZE
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#import <GNUstepGUI/GSDisplayServer.h>
#endif
#include <math.h>
#include <errno.h>
#include <string.h>
#ifndef _WIN32
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#ifndef SIGWINCH
#define SIGWINCH 28
#endif
#include <termios.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <pwd.h>
#ifdef __linux__
#include <sys/prctl.h>
#include <dirent.h>
#endif
#endif

/* The parser sends typed text this way (TerminalParser_VT100.m). */
@interface TerminalParser_VT100 (Send)
- (void)send:(NSString *)string;
@end

@interface TerminalView (Private)
- (BOOL)composeKey:(NSEvent *)event;
- (void)drawMarkedText;
- (void)unmarkText;
- (CGFloat)gridX;
- (void)placeScroller;

- (void)copyToPasteboard:(NSPasteboard *)pasteboard;
- (void)pasteFromPasteboard:(NSPasteboard *)pasteboard;
- (NSPasteboard *)selectionPasteboard;
- (void)poll:(NSTimer *)timer;
- (void)tick:(NSTimer *)timer;
- (void)watchMaster:(BOOL)watch;
- (void)watchMasterWrites:(BOOL)watch;
- (BOOL)writePendingInput;
- (void)sessionEnded;
- (void)updateSessionTitle;

- (void)queueBytes:(const char *)bytes length:(size_t)length;

- (BOOL)cellAtRow:(NSInteger)row column:(int)column cell:(TerminalGlyph *)cell;

- (int)pushLine:(int)columns cells:(const TerminalGlyph *)cells;

- (int)popLine:(int)columns cells:(TerminalGlyph *)cells;

- (void)clearHistory;

- (void)resizeTerminal;
- (void)updateResizeIndicator;
- (void)updateWindowSizeHints;
- (void)updateWindowOpacity;

- (void)updateScroller;

- (void)scrollHistory:(NSScroller *)sender;

- (void)preferencesChanged:(NSNotification *)notification;

- (void)ringBell;
- (void)invalidateTerminalRect:(TerminalRect)rect;
- (void)invalidateCursorAt:(TerminalPosition)position;
- (BOOL)cursorCanBlink;
- (void)advanceBlink;

@end

static NSString *
terminal_cell_string (const TerminalGlyph *cell)
{
  unichar text[6 * 2];
  NSUInteger count = 0;
  int i;
  for (i = 0; i < 6 && cell->chars[i]; i++)
    {
      uint32_t c = cell->chars[i];
      if (c == (uint32_t)-1)
        break;
      if (c > 0xffff && c <= 0x10ffff)
        {
          c -= 0x10000;
          text[count++] = 0xd800 + (c >> 10);
          text[count++] = 0xdc00 + (c & 1023);
        }
      else if (c <= 0xffff)
        text[count++] = c;
    }
  return count ? [NSString stringWithCharacters:text length:count] : @" ";
}

/* Where text layout puts the baseline of a line, from the top of the line
 * (GSHorizontalTypesetter): a font's line gap goes above the ascender. */
static CGFloat
terminal_baseline (NSFont *font)
{
  return MAX ([font defaultLineHeightForFont],
              [font ascender] - [font descender]) + [font descender];
}

/* A character the font can draw inside one cell needs no text layout. The
 * answer is kept per font and character: 0 unknown, 1 yes, 2 no. Nothing
 * clips these glyphs to their cells, and a baseline between two pixels may be
 * moved to one of them, so such a font needs half a pixel to spare. */
static BOOL
terminal_plain_glyph (NSFont *font, unichar c, CGFloat width, CGFloat height,
                      CGFloat scale, NSMutableData *known)
{
  if (c < 0x21 || c == 0x7f || (c >= 0xd800 && c < 0xe000))
    return NO;
  unsigned char *state = (unsigned char *)[known mutableBytes] + c;
  if (!*state)
    {
      *state = 2;
      if ([font glyphIsEncoded:c])
        {
          NSRect box = [font boundingRectForGlyph:c];
          CGFloat top = NSMaxY (box), bottom = NSMinY (box);
          CGFloat baseline = terminal_baseline (font);
          CGFloat slack
              = baseline * scale == rint (baseline * scale) ? 0 : 0.5 / scale;
          /* The cairo backend measures y downwards; "M" tells which way. */
          if (NSMidY ([font boundingRectForGlyph:'M']) < 0)
            {
              top = -NSMinY (box);
              bottom = -NSMaxY (box);
            }
          if (NSMinX (box) >= 0 && NSMaxX (box) <= width
              && top + slack <= baseline
              && bottom - slack >= baseline - height)
            *state = 1;
        }
    }
  return *state == 1;
}

static NSCondition *cleanup_condition;
static NSUInteger cleanup_count;

/* The PTY is serviced while menus track and modal panels run, too. */
static NSArray *
terminal_run_loop_modes (void)
{
  static NSArray *modes = nil;
  if (!modes)
    modes = [[NSArray alloc] initWithObjects:NSDefaultRunLoopMode,
                                             NSEventTrackingRunLoopMode,
                                             NSModalPanelRunLoopMode, nil];
  return modes;
}

/* Blink, title and child checks; output wakes the view by itself. */
#define TERMINAL_TICK 0.5

@implementation TerminalView
+ (void)initialize
{
  if (self == [TerminalView class])
    {
      cleanup_condition = [[NSCondition alloc] init];
#ifdef __linux__
      /* Reap orphaned jobs ourselves instead of relying on desktop PID 1. */
      prctl (PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0);
#endif
    }
}

+ (void)waitForChildCleanup
{
  [cleanup_condition lock];
  while (cleanup_count)
    [cleanup_condition wait];
  [cleanup_condition unlock];
}

- (id)initWithFrame:(NSRect)frame
{
  if ((self = [super initWithFrame:frame]))
    {
      ASSIGNCOPY (_profileName, [TerminalPreferences defaultProfileName]);
      _master = _child = _session = -1;
      _selectionStart = _selectionEnd = -1;
      _cursorVisible = YES;
      _blinkOn = YES;
      _cursorShape = TerminalCursorBlock;
      _font = RETAIN ([TerminalPreferences terminalFont]);
      _boldFont = RETAIN ([[NSFontManager sharedFontManager]
          convertFont:_font
          toHaveTrait:NSBoldFontMask]);
      _cellWidth = ceil (
          [@"M"
              sizeWithAttributes:[NSDictionary
                                     dictionaryWithObject:_font
                                                   forKey:NSFontAttributeName]]
              .width);
      _cellHeight = ceil ([_font ascender] - [_font descender]);
      _history = [[NSMutableArray alloc] init];
      _pendingInput = [[NSMutableData alloc] init];
      CGFloat scrollerWidth = [NSScroller scrollerWidth];
      _historyScroller = [[NSScroller alloc]
          initWithFrame:NSMakeRect (0, 0, scrollerWidth, frame.size.height)];
      [_historyScroller setTarget:self];
      [_historyScroller setAction:@selector (scrollHistory:)];
      [self addSubview:_historyScroller];
      RELEASE (_historyScroller);
      [self placeScroller];
      /* Workspace's Scroller style moves the scroller at once. */
      [[NSDistributedNotificationCenter defaultCenter]
          addObserver:self
             selector:@selector (desktopSettingsChanged:)
                 name:@"org.nextbsd.DesktopSettingsChanged"
               object:nil];
      _rows = MAX (2, (int)(frame.size.height / _cellHeight));
      _columns = MAX (
          2, (int)(MAX (0, frame.size.width - scrollerWidth) / _cellWidth));
      _terminal = [[TerminalParser_VT100 alloc] initWithTerminalScreen:self
                                   width:_columns height:_rows];
      [self preferencesChanged:nil];
      [[NSNotificationCenter defaultCenter]
          addObserver:self
             selector:@selector (preferencesChanged:)
                 name:TerminalPreferencesDidChangeNotification
               object:nil];
      [[NSNotificationCenter defaultCenter]
          addObserver:self selector:@selector (wallpaperWindowMoved:)
          name:NSWindowDidMoveNotification object:nil];
      [self setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    }
  return self;
}

- (void)dealloc
{
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  [[NSDistributedNotificationCenter defaultCenter] removeObserver:self];
  [self stop];
  if (_terminal)
    RELEASE (_terminal);
  RELEASE (_font);
  RELEASE (_boldFont);
  RELEASE (_plainFont);
  RELEASE (_plainBoldFont);
  RELEASE (_plainGlyphs);
  RELEASE (_plainBoldGlyphs);
  RELEASE (_history);
  RELEASE (_foregroundColor);
  RELEASE (_backgroundColor);
  RELEASE (_wallpaper);
  RELEASE (_cursorColor);
  RELEASE (_pendingInput);
  RELEASE (_directory);
  RELEASE (_shellPath);
  RELEASE (_profileName);
#ifdef TERMINAL_X11_RESIZE
  if (_resizeDisplay)
    XCloseDisplay ((Display *)_resizeDisplay);
#endif
  DEALLOC;
}

- (NSSize)contentSizeForColumns:(NSUInteger)columns rows:(NSUInteger)rows
{
  return NSMakeSize (columns * _cellWidth + [NSScroller scrollerWidth],
                     rows * _cellHeight);
}

- (BOOL)isFlipped
{
  return YES;
}

- (void)ringBell
{
  if (_audibleBell)
    NSBeep ();
}

- (NSString *)profileName
{
  return _profileName;
}

- (void)setProfileName:(NSString *)name
{
  if (![[TerminalPreferences profileNames] containsObject:name])
    return;
  ASSIGN (_profileName, name);
  [self preferencesChanged:nil];
}

- (void)preferencesChanged:(NSNotification *)notification
{
  if (notification && [notification object]
      && ![[notification object] isEqual:_profileName])
    return;
  NSString *replacement =
      [[notification userInfo] objectForKey:@"replacementProfile"];
  if (replacement)
    ASSIGN (_profileName, replacement);
  TerminalPreferences *preferences = AUTORELEASE (
      [[TerminalPreferences alloc] initWithProfileName:_profileName]);
  ASSIGN (_font, [preferences terminalFont]);
  NSFont *bold = [[NSFontManager sharedFontManager] convertFont:_font
                                                    toHaveTrait:NSBoldFontMask];
  ASSIGN (_boldFont, bold ? bold : _font);
  /* The next -drawRect: chooses these again. */
  DESTROY (_plainFont);
  _cellWidth = ceil (
      [@"M" sizeWithAttributes:[NSDictionary
                                   dictionaryWithObject:_font
                                                 forKey:NSFontAttributeName]]
          .width);
  _cellHeight = ceil ([_font ascender] - [_font descender]);
  ASSIGN (_foregroundColor, [preferences terminalForegroundColor]);
  ASSIGN (_backgroundColor, [preferences terminalBackgroundColor]);
  ASSIGN (_cursorColor, [preferences terminalCursorColor]);
  _transparency = [preferences terminalTransparencyEnabled]
      ? [preferences terminalTransparency] : 0;
  /* Only X11 needs the desktop sampled behind the window; elsewhere the
     window is drawn see-through and the server blends it. */
  _windowTransparency = _transparency > 0
      && ![GSCurrentServer () isKindOfClass:NSClassFromString (@"XGServer")];
  _transparencySampleInterval = [preferences terminalTransparencySampleInterval];
  _transparencySampleOnMoveOnly = [preferences terminalTransparencySampleOnMoveOnly];
  if (_transparency > 0 && !_windowTransparency && !_wallpaper)
    {
      _wallpaper = [[TerminalWallpaper alloc] init];
      _lastWallpaperUpdate = 0;
    }
  if (_transparency == 0 || _windowTransparency)
    DESTROY (_wallpaper);
  [self updateWindowOpacity];
  _preferredCursorShape = [preferences terminalCursorShape];
  _scrollbackLimit = [preferences terminalScrollbackLines];
  if ([_history count] > _scrollbackLimit)
    {
      [_history removeObjectsInRange:NSMakeRange (0, [_history count]
                                                         - _scrollbackLimit)];
      _selectionStart = _selectionEnd = -1;
    }
  _scrollOffset = MIN (_scrollOffset, (NSInteger)[_history count]);
  _audibleBell = [preferences terminalAudibleBell];
  _allowCursorBlink = [preferences terminalCursorBlink];
  _closeOnExit = [preferences terminalCloseOnExit];
  _confirmClose = [preferences terminalConfirmClose];
  _showProcess = [preferences terminalShowProcess];
  [self updateSessionTitle];
  _blinkOn = YES;
  _lastBlink = [NSDate timeIntervalSinceReferenceDate];
  [self resizeTerminal];
  [self updateScroller];
  [self setNeedsDisplay:YES];
}

- (BOOL)isOpaque
{
  return !_windowTransparency;
}

- (void)updateWindowOpacity
{
  NSWindow *window = [self window];
  if (window && [window contentView] == self)
    {
      [window setOpaque:!_windowTransparency];
      if (_windowTransparency)
        [window setBackgroundColor:[NSColor clearColor]];
    }
}

- (BOOL)acceptsFirstResponder
{
  return YES;
}

- (BOOL)becomeFirstResponder
{
  _blinkOn = YES;
  _lastBlink = [NSDate timeIntervalSinceReferenceDate];
  [[self window] setAcceptsMouseMovedEvents:YES];
  [_terminal focusChanged:YES];
  [self setNeedsDisplay:YES];
  return YES;
}

- (BOOL)resignFirstResponder
{
  [_terminal focusChanged:NO];
  [self setNeedsDisplay:YES];
  return YES;
}

- (void)viewWillMoveToWindow:(NSWindow *)window
{
  NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
  if ([self window])
    [center removeObserver:self name:NSWindowDidExposeNotification object:[self window]];
  _wallpaperWindowExposed = NO;
  _lastWallpaperUpdate = 0;
  if (window)
    [center addObserver:self selector:@selector (wallpaperWindowExposed:)
                   name:NSWindowDidExposeNotification object:window];
  {
    NSEnumerator *enumerator =
        [[NSArray arrayWithObjects:NSWindowWillCloseNotification,
                                   NSWindowDidBecomeKeyNotification,
                                   NSWindowDidResignKeyNotification, nil]
            objectEnumerator];
    NSString *name;
    while ((name = [enumerator nextObject]) != nil)
      {
        if ([self window])
          [center removeObserver:self name:name object:[self window]];
        if (window)
          [center addObserver:self
                     selector:[name isEqual:NSWindowWillCloseNotification]
                                  ? @selector (windowClosing:)
                                  : @selector (windowFocusChanged:)
                         name:name
                       object:window];
      }
  }
  [super viewWillMoveToWindow:window];
}

- (void)windowFocusChanged:(NSNotification *)notification
{
  /* Show the cursor immediately on either side of a focus change. */
  _blinkOn = YES;
  _lastBlink = [NSDate timeIntervalSinceReferenceDate];
  [self setNeedsDisplay:YES];
}

- (void)windowClosing:(NSNotification *)notification
{
  [self stop];
}

- (BOOL)isRunning
{
  return _master >= 0;
}

- (void)invalidateTerminalRect:(TerminalRect)rect
{
  /* While browsing history, screen rows and visible rows no longer coincide. */
  if (_scrollOffset)
    {
      if (_collectingDamage)
        _pendingDamage = [self bounds];
      else
        [self setNeedsDisplay:YES];
      return;
    }
  /* Include neighbouring cells so either half of a wide glyph is repainted. */
  int start = MAX (0, rect.start_col - 1),
      end = MIN (_columns, rect.end_col + 1);
  NSRect damage = NSMakeRect ([self gridX] + start * _cellWidth,
                              rect.start_row * _cellHeight,
                              (end - start) * _cellWidth,
                              (rect.end_row - rect.start_row) * _cellHeight);
  if (_collectingDamage)
    _pendingDamage = NSIsEmptyRect (_pendingDamage)
                         ? damage : NSUnionRect (_pendingDamage, damage);
  else
    [self setNeedsDisplayInRect:damage];
}

- (void)invalidateCursorAt:(TerminalPosition)position
{
  if (_scrollOffset)
    return;
  TerminalRect rect
      = { position.row, position.row + 1, position.col, position.col + 1 };
  [self invalidateTerminalRect:rect];
}

- (BOOL)cursorCanBlink
{
  return _allowCursorBlink && _cursorBlink && [self isRunning] &&
         [NSApp isActive] && [[self window] isKeyWindow] &&
         [[self window] firstResponder] == self;
}

- (void)advanceBlink
{
  _blinkOn = !_blinkOn;
  if (![[self window] isVisible])
    return;
  if (_cursorVisible && !_scrollOffset && [self cursorCanBlink])
    {
      TerminalPosition cursor;
      cursor = [_terminal cursorPosition];
      [self invalidateCursorAt:cursor];
    }
  /* ANSI blinking text remains independent of the cursor preference/focus. */
  NSInteger first = (_alternateScreen ? 0 : [_history count]) - _scrollOffset;
  int row, col;
  for (row = 0; row < _rows; row++)
    for (col = 0; col < _columns; col++)
      {
        TerminalGlyph cell;
        if ([self cellAtRow:first + row column:col cell:&cell]
            && (cell.attributes & TerminalBlink))
          [self setNeedsDisplayInRect:NSMakeRect ([self gridX]
                                                      + col * _cellWidth,
                                                  row * _cellHeight,
                                                  MAX (1, cell.width)
                                                      * _cellWidth,
                                                  _cellHeight)];
      }
}

- (void)ts_sendCString:(const char *)bytes length:(int)length
{
  [self queueBytes:bytes length:length];
}

- (void)ts_goto:(int)x :(int)y
{
  TerminalPosition position = { y, x };
  if (position.row != _cursorPosition.row || position.col != _cursorPosition.col)
    {
      [self invalidateCursorAt:_cursorPosition];
      [self invalidateCursorAt:position];
      _cursorPosition = position;
    }
}

- (void)ts_putChar:(screen_char_t)cell count:(int)count at:(int)x :(int)y
{
  TerminalRect rect = { y, y + 1, x, x + count };
  [self invalidateTerminalRect:rect];
}

- (void)ts_setTitle:(NSString *)title type:(int)type
{
  /* Session titles are owned by the application. */
}

- (void)ts_setCursorVisible:(BOOL)visible
{
  if (_cursorVisible != visible)
    [self invalidateCursorAt:_cursorPosition];
  _cursorVisible = visible;
}

- (void)ts_setCursorShape:(int)shape blink:(BOOL)blink
{
  _cursorShape = shape;
  _cursorBlink = blink;
  [self invalidateCursorAt:_cursorPosition];
}

- (void)ts_setAlternate:(BOOL)enabled
{
  _alternateScreen = enabled;
  _scrollOffset = 0;
  _selectionStart = _selectionEnd = -1;
  [self setNeedsDisplay:YES];
}

- (void)ts_setMouse:(BOOL)enabled
{
  _mouseReporting = enabled;
}

- (void)ts_clearScrollback
{
  [self clearHistory];
}

- (void)ts_appendScrollback:(const screen_char_t *)cells count:(int)count
{
  TerminalGlyph *line = calloc (count, sizeof (*line));
  if (!line) return;
  int i;
  for (i = 0; i < count; i++) line[i] = cells[i].originalCell;
  [self pushLine:count cells:line];
  free (line);
}

- (BOOL)ts_popScrollback:(screen_char_t *)cells count:(int)count
{
  TerminalGlyph *line = calloc (count, sizeof (*line));
  if (!line) return NO;
  BOOL result = [self popLine:count cells:line];
  int i;
  for (i = 0; i < count; i++)
    {
      memset (&cells[i], 0, sizeof (cells[i]));
      cells[i].originalCell = line[i];
      if (!line[i].width) cells[i].ch = MULTI_CELL_GLYPH;
    }
  free (line);
  return result;
}

- (void)clearHistory
{
  [_history removeAllObjects];
  _scrollOffset = 0;
  _selectionStart = _selectionEnd = -1;
  [self setNeedsDisplay:YES];
}

- (int)pushLine:(int)columns cells:(const TerminalGlyph *)cells
{
  if (!_scrollbackLimit)
    return 1;
  [_history addObject:[NSData dataWithBytes:cells
                                     length:columns * sizeof (*cells)]];
  if ([_history count] > _scrollbackLimit)
    {
      [_history removeObjectAtIndex:0];
      _selectionStart = _selectionEnd = -1;
    }
  if (_scrollOffset)
    _scrollOffset = MIN ((NSInteger)[_history count], _scrollOffset + 1);
  return 1;
}

- (int)popLine:(int)columns cells:(TerminalGlyph *)cells
{
  NSData *line = [_history lastObject];
  if (!line)
    return 0;
  memset (cells, 0, columns * sizeof (*cells));
  int col;
  for (col = 0; col < columns; col++)
    {
      cells[col].width = 1;
      cells[col].fg.kind = TerminalColorDefaultForeground;
      cells[col].bg.kind = TerminalColorDefaultBackground;
    }
  memcpy (cells, [line bytes], MIN ([line length], columns * sizeof (*cells)));
  [_history removeLastObject];
  _scrollOffset = MIN (_scrollOffset, (NSInteger)[_history count]);
  return 1;
}

- (void)consumeData:(NSData *)data
{
  /* The parser reports every cell in a dirty row. Submit one AppKit damage
   * region per batch, including the old and new cursor positions. */
  _pendingDamage = NSZeroRect;
  _collectingDamage = YES;
  [_terminal processBytes:[data bytes] length:[data length]];
  _collectingDamage = NO;
  if (!NSIsEmptyRect (_pendingDamage))
    [self setNeedsDisplayInRect:_pendingDamage];
  [self updateScroller];
}

- (void)queueBytes:(const char *)bytes length:(size_t)length
{
  if (_master < 0)
    return;
  [_pendingInput appendBytes:bytes length:length];
  /* Send keystrokes at once; whatever the PTY can't take yet waits for the
   * run loop to report room. */
  [self writePendingInput];
  [self watchMasterWrites:[_pendingInput length] > 0];
}

- (void)sendData:(NSData *)data
{
  [self queueBytes:[data bytes] length:[data length]];
}

/*
 * The scroller's side follows GNUstep's NSScrollViewInterfaceStyle, as an
 * NSScrollView's does: the left (NeXTSTEP), or the right with the Mac or
 * Windows style (Workspace Preferences' Scroller style writes it). The
 * grid starts beside it.
 */
static BOOL
TerminalScrollerOnLeft (void)
{
  NSInterfaceStyle style = NSInterfaceStyleForKey (@"NSScrollViewInterfaceStyle", nil);
  return style != NSMacintoshInterfaceStyle && style != NSWindows95InterfaceStyle;
}

- (CGFloat)gridX
{
  return TerminalScrollerOnLeft () ? [NSScroller scrollerWidth] : 0;
}

- (void)placeScroller
{
  CGFloat width = [NSScroller scrollerWidth];
  NSRect bounds = [self bounds];
  BOOL left = TerminalScrollerOnLeft ();
  [_historyScroller setFrame:NSMakeRect (left ? 0 : NSWidth (bounds) - width, 0, width,
                                         NSHeight (bounds))];
  [_historyScroller setAutoresizingMask:(left ? NSViewMaxXMargin : NSViewMinXMargin)
                                        | NSViewHeightSizable];
}

- (void)desktopSettingsChanged:(NSNotification *)notification
{
  if (![[[notification userInfo] objectForKey:@"key"] isEqual:@"NBScrollerStyle"])
    return;
  /* Re-reading the defaults empties GNUstep's interface style cache. */
  [[NSUserDefaults standardUserDefaults] synchronize];
  [self placeScroller];
  [self setNeedsDisplay:YES];
}

- (void)setFrame:(NSRect)frame
{
  BOOL resized = !NSEqualSizes ([self frame].size, frame.size);
  [super setFrame:frame];
  if (_terminal && resized)
    [self updateResizeIndicator];
  /* NSTabView uses setFrame: when installing a selected tab. GNUstep does
   not route that change through setFrameSize:. */
  if (_terminal)
    [self resizeTerminal];
}

- (void)setFrameSize:(NSSize)size
{
  BOOL resized = !NSEqualSizes ([self frame].size, size);
  [super setFrameSize:size];
  if (_terminal && resized)
    [self updateResizeIndicator];
  if (_terminal)
    [self resizeTerminal];
}

- (BOOL)resizeMouseIsDown
{
#ifdef TERMINAL_X11_RESIZE
  if (!_resizeDisplay)
    _resizeDisplay = XOpenDisplay (NULL);
  if (_resizeDisplay)
    {
      Display *display = (Display *)_resizeDisplay;
      Window root, child;
      int rootX, rootY, x, y;
      unsigned int mask;
      if (XQueryPointer (display, DefaultRootWindow (display), &root, &child,
                         &rootX, &rootY, &x, &y, &mask))
        return (mask & (Button1Mask | Button2Mask | Button3Mask)) != 0;
    }
#endif
  return [NSEvent pressedMouseButtons] != 0;
}

- (void)checkResizeEnded:(NSTimer *)timer
{
  if ([self resizeMouseIsDown])
    return;
  _showResizeIndicator = NO;
  [_resizeTimer invalidate];
  DESTROY (_resizeTimer);
  [self setNeedsDisplay:YES];
}

- (void)viewWillStartLiveResize
{
  [super viewWillStartLiveResize];
  [self setNeedsDisplay:YES];
}

- (void)viewDidEndLiveResize
{
  [super viewDidEndLiveResize];
  _showResizeIndicator = NO;
  [_resizeTimer invalidate];
  DESTROY (_resizeTimer);
  [self setNeedsDisplay:YES];
}

- (void)updateResizeIndicator
{
  /* GNUstep's X11 backend does not send live-resize callbacks. Query the
   pointer independently of events, since the window manager owns the drag. */
  if ([[self window] isVisible] && ![self inLiveResize] &&
      [self resizeMouseIsDown])
    {
      _showResizeIndicator = YES;
      if (!_resizeTimer)
        {
          _resizeTimer = RETAIN ([NSTimer
              timerWithTimeInterval:0.03
                             target:self
                           selector:@selector (checkResizeEnded:)
                           userInfo:nil
                            repeats:YES]);
          {
            NSEnumerator *enumerator =
                [[NSArray arrayWithObjects:NSDefaultRunLoopMode,
                                           NSEventTrackingRunLoopMode,
                                           NSModalPanelRunLoopMode, nil]
                    objectEnumerator];
            NSString *mode;
            while ((mode = [enumerator nextObject]) != nil)
              [[NSRunLoop mainRunLoop] addTimer:_resizeTimer forMode:mode];
          }
        }
    }
  [self setNeedsDisplay:YES];
}

- (void)viewDidMoveToWindow
{
  [super viewDidMoveToWindow];
  [self updateWindowSizeHints];
  [self updateWindowOpacity];
}

- (void)updateWindowSizeHints
{
  NSWindow *window = [self window];
  if (!window || [window contentView] != self)
    return;
  /* The X11 backend rewrites WM_NORMAL_HINTS during mapping and resizing,
     losing our PBaseSize. Without it, window managers use PMinSize as the
     grid origin, so the minimum content size must also be cell-aligned. */
  NSSize minimum = [window contentRectForFrameRect:
      NSMakeRect (0, 0, 240, 140)].size;
  minimum = [self contentSizeForColumns:
      MAX (2, (NSUInteger)ceil (MAX (0, minimum.width -
          [NSScroller scrollerWidth]) / _cellWidth))
      rows:MAX (2, (NSUInteger)ceil (MAX (0, minimum.height) / _cellHeight))];
  if (!NSEqualSizes ([window contentMinSize], minimum))
    [window setContentMinSize:minimum];
  NSSize increments = NSMakeSize (_cellWidth, _cellHeight);
  if (!NSEqualSizes ([window resizeIncrements], increments))
    [window setResizeIncrements:increments];
#ifdef TERMINAL_X11_RESIZE
  GSDisplayServer *server = GSServerForWindow (window);
  /* windowRef is an XID only for the X11 backend. */
  if (![server respondsToSelector:@selector (xDisplayRootWindow)])
    return;
  Display *display = (Display *)[server serverDevice];
  Window xid = (Window)[window windowRef];
  XSizeHints hints;
  XWindowAttributes attributes;
  long supplied;
  if (!xid || !XGetWMNormalHints (display, xid, &hints, &supplied)
      || !XGetWindowAttributes (display, xid, &attributes))
    return;
  /* Exclude the scroller and any client-side decoration from the grid count. */
  int baseWidth = MAX (0, attributes.width - [self bounds].size.width) +
                  [NSScroller scrollerWidth];
  int baseHeight = MAX (0, attributes.height - [self bounds].size.height);
  if (!(hints.flags & PBaseSize) || hints.base_width != baseWidth
      || hints.base_height != baseHeight)
    {
      hints.flags |= PBaseSize;
      hints.base_width = baseWidth;
      hints.base_height = baseHeight;
      XSetWMNormalHints (display, xid, &hints);
      XFlush (display);
    }
#endif
}

- (void)resizeTerminal
{
  [self updateWindowSizeHints];
  int rows
      = MIN (1000, MAX (2, (int)([self bounds].size.height / _cellHeight)));
  int cols = MIN (1000, MAX (2, (int)(MAX (0, [self bounds].size.width -
                                                  [NSScroller scrollerWidth])
                                      / _cellWidth)));
  [self updateScroller];
  if (rows == _rows && cols == _columns)
    return;
  _rows = rows;
  _columns = cols;
  _selectionStart = _selectionEnd = -1;
  [_terminal setTerminalScreenWidth:cols height:rows];
#ifndef _WIN32
  if (_master >= 0)
    {
      struct winsize size;
      memset (&size, 0, sizeof (size));
      size.ws_row = rows;
      size.ws_col = cols;
      ioctl (_master, TIOCSWINSZ, &size);
    }
#endif
  [_terminal flush];
  [self updateScroller];
  [self setNeedsDisplay:YES];
}

- (BOOL)startInDirectory:(NSString *)directory error:(NSError **)error
{
  /* Use the final visible bounds before creating the PTY, and refresh an
   existing session when a previously hidden tab is selected again. */
  [self resizeTerminal];
  if ([self isRunning])
    return YES;
  int failure = 0;
#ifndef _WIN32
  NSDictionary *environment = [[NSProcessInfo processInfo] environment];
  NSString *shell = [environment objectForKey:@"SHELL"];
  if (![shell isAbsolutePath]
      || ![[NSFileManager defaultManager] isExecutableFileAtPath:shell])
    {
      struct passwd *user = getpwuid (getuid ());
      shell = user && user->pw_shell
                  ? [NSString stringWithUTF8String:user->pw_shell]
                  : @"/bin/sh";
    }
  if (![[NSFileManager defaultManager] isExecutableFileAtPath:shell])
    shell = @"/bin/sh";
  ASSIGNCOPY (_shellPath, shell);
  BOOL isDirectory = NO;
  if (![directory isAbsolutePath]
      || ![[NSFileManager defaultManager] fileExistsAtPath:directory
                                               isDirectory:&isDirectory]
      || !isDirectory)
    failure = ENOENT;
  else
    {
      _master = posix_openpt (O_RDWR | O_NOCTTY);
      if (_master < 0)
        failure = errno;
      else if (grantpt (_master) < 0 || unlockpt (_master) < 0)
        failure = errno;
    }
  char *slaveName = !failure ? ptsname (_master) : NULL;
  if (!failure && !slaveName)
    failure = errno ? errno : EIO;
  if (!failure)
    {
      fcntl (_master, F_SETFD, FD_CLOEXEC);
      fcntl (_master, F_SETFL, O_NONBLOCK);
      struct winsize size;
      memset (&size, 0, sizeof (size));
      size.ws_row = _rows;
      size.ws_col = _columns;
      ioctl (_master, TIOCSWINSZ, &size);
      /* Prepare all strings before fork; the child only calls POSIX functions.
       */
      NSMutableDictionary *env =
          [NSMutableDictionary dictionaryWithDictionary:environment];
      [env setObject:@"xterm-256color" forKey:@"TERM"];
      [env setObject:@"truecolor" forKey:@"COLORTERM"];
      [env setObject:directory forKey:@"PWD"];
      [env removeObjectForKey:@"COLUMNS"];
      [env removeObjectForKey:@"LINES"];
      char **envp = calloc ([env count] + 1, sizeof (char *));
      NSEnumerator *keys = [env keyEnumerator];
      NSString *key;
      NSUInteger index = 0;
      while ((key = [keys nextObject]) != nil)
        envp[index++] = strdup (
            [[NSString stringWithFormat:@"%@=%@", key, [env objectForKey:key]]
                UTF8String]);
      char *program = strdup ([shell fileSystemRepresentation]);
      char *cwd = strdup ([directory fileSystemRepresentation]);
      char *slave = strdup (slaveName);
      char *argv[] = { program, "-i", NULL };
      long maxFD = sysconf (_SC_OPEN_MAX);
      if (maxFD < 0)
        maxFD = 1024;
      pid_t child = fork ();
      if (child == 0)
        {
          int fd;
          unsigned int signalIndex;
          int signals[] = { SIGINT,  SIGQUIT, SIGTERM, SIGHUP,  SIGCHLD,
                            SIGPIPE, SIGTSTP, SIGTTIN, SIGTTOU, SIGWINCH };
          sigset_t mask;
          sigemptyset (&mask);
          sigprocmask (SIG_SETMASK, &mask, NULL);
          for (signalIndex = 0;
               signalIndex < sizeof (signals) / sizeof (signals[0]);
               signalIndex++)
            signal (signals[signalIndex], SIG_DFL);
          if (setsid () < 0)
            _exit (126);
          fd = open (slave, O_RDWR);
          if (fd < 0)
            _exit (126);
          ioctl (fd, TIOCSCTTY, 0);
#ifdef IUTF8
          struct termios settings;
          if (tcgetattr (fd, &settings) == 0)
            {
              settings.c_iflag |= IUTF8;
              tcsetattr (fd, TCSANOW, &settings);
            }
#endif
          dup2 (fd, 0);
          dup2 (fd, 1);
          dup2 (fd, 2);
          for (fd = 3; fd < maxFD; fd++)
            close (fd);
          if (chdir (cwd) < 0)
            {
              const char message[]
                  = "Terminal: cannot enter working directory\r\n";
              write (2, message, sizeof (message) - 1);
              _exit (126);
            }
          execve (program, argv, envp);
          {
            const char message[] = "Terminal: cannot execute shell\r\n";
            write (2, message, sizeof (message) - 1);
            _exit (127);
          }
        }
      if (child < 0)
        failure = errno;
      else
        _session = _child = child;
      for (index = 0; envp[index]; index++)
        free (envp[index]);
      free (envp);
      free (program);
      free (cwd);
      free (slave);
    }
#else
  failure = ENOSYS;
#endif
  if (failure)
    {
#ifndef _WIN32
      if (_master >= 0)
        close (_master);
#endif
      _master = -1;
      if (error)
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain
                                     code:failure
                                 userInfo:nil];
      return NO;
    }
  ASSIGN (_directory, directory);
  _ended = NO;
  _blinkOn = YES;
  _lastBlink = [NSDate timeIntervalSinceReferenceDate];
  [self clearHistory];
  [_pendingInput setLength:0];
  [_terminal reset:YES];
  [_terminal flush];
  _childExited = NO;
  /* Output and EOF arrive through the run loop watching the PTY; the timer
   * only blinks, updates the title and notices a shell that exited while a
   * background job keeps the PTY open. */
  _timer = RETAIN ([NSTimer timerWithTimeInterval:TERMINAL_TICK
                                           target:self
                                         selector:@selector (tick:)
                                         userInfo:nil
                                          repeats:YES]);
  NSEnumerator *modes = [terminal_run_loop_modes () objectEnumerator];
  NSString *mode;
  while ((mode = [modes nextObject]) != nil)
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:mode];
  [self watchMaster:YES];
  return YES;
}

#ifndef _WIN32

+ (void)reapChild:(NSArray *)processes
{
  CREATE_AUTORELEASE_POOL (pool);
  pid_t child = [[processes objectAtIndex:0] intValue];
  pid_t foreground = [[processes objectAtIndex:1] intValue];
#ifdef __linux__
  (void)foreground;
#endif
  int status, attempts;
#ifdef __linux__
  /* Limit signals and waitpid to this terminal's session, never other windows
     or unrelated application children. The session leader is reaped last. */
  for (attempts = 0; attempts < 100; attempts++)
    {
      BOOL remaining = NO;
      DIR *directory = opendir ("/proc");
      struct dirent *entry;
      if (directory)
        {
          while ((entry = readdir (directory)))
            {
              char *end;
              long number = strtol (entry->d_name, &end, 10);
              if (*end || number <= 0 || number == child)
                continue;
              pid_t pid = (pid_t)number;
              if (getsid (pid) != child)
                continue;
              if (attempts == 0)
                kill (pid, SIGHUP);
              if (attempts >= 50)
                kill (pid, SIGKILL);
              pid_t result = waitpid (pid, &status, WNOHANG);
              if (result != pid && getsid (pid) == child)
                remaining = YES;
            }
          closedir (directory);
        }
      if (!remaining)
        break;
      if (attempts == 50 && getsid (child) == child)
        kill (child, SIGKILL);
      usleep (20000);
    }
#else
  for (attempts = 0; attempts < 50; attempts++)
    {
      if (!(foreground > 0 && foreground != child
            && getsid (foreground) == child))
        break;
      usleep (20000);
    }
  if (foreground > 0 && getsid (foreground) == child)
    kill (-foreground, SIGKILL);
#endif
  /* A shell can itself ignore HUP. waitpid is off the UI thread. */
  for (attempts = 0; attempts < 50; attempts++)
    {
      pid_t result = waitpid (child, &status, WNOHANG);
      if (result == child || (result < 0 && errno == ECHILD))
        break;
      usleep (20000);
    }
  if (attempts == 50)
    {
      if (getsid (child) == child)
        {
          kill (-child, SIGKILL);
          kill (child, SIGKILL);
        }
      while (waitpid (child, &status, 0) < 0 && errno == EINTR)
        {
        }
    }
  [cleanup_condition lock];
  cleanup_count--;
  [cleanup_condition broadcast];
  [cleanup_condition unlock];
  RELEASE (pool);
}
#endif

- (void)stop
{
  [_resizeTimer invalidate];
  DESTROY (_resizeTimer);
  _showResizeIndicator = NO;
  [_timer invalidate];
  DESTROY (_timer);
#ifndef _WIN32
  pid_t foreground = _master >= 0 ? tcgetpgrp (_master) : -1;
  if (_session > 0)
    {
      if (foreground > 0 && getsid (foreground) == _session)
        kill (-foreground, SIGHUP);
      if (getsid (_session) == _session)
        {
          kill (-_session, SIGHUP);
          kill (_session, SIGHUP);
        }
      [cleanup_condition lock];
      cleanup_count++;
      [cleanup_condition unlock];
      [NSThread
          detachNewThreadSelector:@selector (reapChild:)
                         toTarget:[self class]
                       withObject:[NSArray
                                      arrayWithObjects:
                                          [NSNumber numberWithInt:_session],
                                          [NSNumber numberWithInt:foreground],
                                          nil]];
    }
  [self watchMaster:NO];
  if (_master >= 0)
    close (_master);
#endif
  _session = _child = _master = -1;
  _childExited = NO;
  [self updateSessionTitle];
  [_pendingInput setLength:0];
  _pendingInputOffset = 0;
}

- (BOOL)hasActiveJobs
{
#ifndef _WIN32
  if (_master < 0 || _session <= 0)
    return NO;
  pid_t foreground = tcgetpgrp (_master);
  if (foreground > 0 && foreground != _session)
    return YES;
#ifdef __linux__
  /* exec can replace the shell without changing its process group. */
  struct stat shellInfo, processInfo;
  NSString *executable = [NSString stringWithFormat:@"/proc/%d/exe", _session];
  if (_shellPath && stat ([_shellPath fileSystemRepresentation], &shellInfo) == 0
      && stat ([executable fileSystemRepresentation], &processInfo) == 0
      && (shellInfo.st_dev != processInfo.st_dev
          || shellInfo.st_ino != processInfo.st_ino))
    return YES;
  /* Include background and stopped jobs, but not the idle login shell. */
  DIR *directory = opendir ("/proc");
  struct dirent *entry;
  if (directory)
    {
      BOOL found = NO;
      while ((entry = readdir (directory)))
        {
          char *end;
          long number = strtol (entry->d_name, &end, 10);
          if (*end == 0 && number > 0 && number != _session
              && getsid ((pid_t)number) == _session)
            {
              found = YES;
              break;
            }
        }
      closedir (directory);
      return found;
    }
#endif
#endif
  return NO;
}

- (BOOL)requiresCloseConfirmation
{
  return _confirmClose && [self hasActiveJobs];
}

- (NSString *)runningProcessName
{
#ifdef __linux__
  if (_master >= 0)
    {
      pid_t foreground = tcgetpgrp (_master);
      if (foreground > 0)
        {
          NSString *path = [NSString stringWithFormat:@"/proc/%d/comm",
                                                     (int)foreground];
          NSString *name = [NSString stringWithContentsOfFile:path
                                      encoding:NSUTF8StringEncoding error:NULL];
          return [name stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        }
    }
#elif !defined(_WIN32)
  if (_master >= 0)
    {
      pid_t foreground = tcgetpgrp (_master);
      char name[64];
      if (foreground > 0 && foreground != _session
          && terminal_process_name (foreground, name, sizeof (name)) == 0)
        return [NSString stringWithUTF8String:name];
    }
#endif
  return nil;
}

- (void)updateSessionTitle
{
  if (!_directory)
    return;
#ifdef __linux__
  if (_child > 0)
    {
      char path[64], directory[4096];
      snprintf (path, sizeof (path), "/proc/%d/cwd", _child);
      ssize_t length = readlink (path, directory, sizeof (directory) - 1);
      if (length > 0)
        {
          directory[length] = 0;
          NSString *current = [[NSFileManager defaultManager]
              stringWithFileSystemRepresentation:directory length:length];
          if (current)
            ASSIGNCOPY (_directory, current);
        }
    }
#elif !defined(_WIN32)
  if (_child > 0)
    {
      char directory[4096];
      if (terminal_process_cwd (_child, directory, sizeof (directory)) == 0)
        {
          NSString *current = [[NSFileManager defaultManager]
              stringWithFileSystemRepresentation:directory
                                          length:strlen (directory)];
          if (current)
            ASSIGNCOPY (_directory, current);
        }
    }
#endif
  NSString *process = _showProcess ? [self runningProcessName] : nil;
  NSString *title = [process length]
      ? [NSString stringWithFormat:NSLocalizedString(@"Terminal — %@ — %@", nil), _directory, process]
      : [NSString stringWithFormat:NSLocalizedString(@"Terminal — %@", nil), _directory];
  if (![[[self window] title] isEqual:title])
    [[self window] setTitle:title];
}

#ifndef _WIN32
- (void)watchMaster:(BOOL)watch
{
  if (watch == _watchingMaster || (watch && _master < 0))
    return;
  if (!watch)
    [self watchMasterWrites:NO];
  NSRunLoop *loop = [NSRunLoop mainRunLoop];
  NSEnumerator *modes = [terminal_run_loop_modes () objectEnumerator];
  NSString *mode;
  while ((mode = [modes nextObject]) != nil)
    {
      if (watch)
        [loop addEvent:(void *)(intptr_t)_master
                  type:ET_RDESC
               watcher:self
               forMode:mode];
      else
        [loop removeEvent:(void *)(intptr_t)_master
                     type:ET_RDESC
                  forMode:mode
                      all:YES];
    }
  _watchingMaster = watch;
}

- (void)watchMasterWrites:(BOOL)watch
{
  if (watch == _watchingMasterWrites || (watch && !_watchingMaster))
    return;
  NSRunLoop *loop = [NSRunLoop mainRunLoop];
  NSEnumerator *modes = [terminal_run_loop_modes () objectEnumerator];
  NSString *mode;
  while ((mode = [modes nextObject]) != nil)
    {
      if (watch)
        [loop addEvent:(void *)(intptr_t)_master
                  type:ET_WDESC
               watcher:self
               forMode:mode];
      else
        [loop removeEvent:(void *)(intptr_t)_master
                     type:ET_WDESC
                  forMode:mode
                      all:YES];
    }
  _watchingMasterWrites = watch;
}

- (void)receivedEvent:(void *)data
                 type:(RunLoopEventType)type
                extra:(void *)extra
              forMode:(NSString *)mode
{
  if ((int)(intptr_t)data == _master)
    [self poll:nil];
}

/* NO when the PTY can no longer take input. */
- (BOOL)writePendingInput
{
  if (_master < 0 || ![_pendingInput length])
    return YES;
  ssize_t count
      = write (_master,
               (const char *)[_pendingInput bytes] + _pendingInputOffset,
               MIN (65536, [_pendingInput length] - _pendingInputOffset));
  if (count > 0)
    {
      _pendingInputOffset += count;
      if (_pendingInputOffset == [_pendingInput length])
        {
          [_pendingInput setLength:0];
          _pendingInputOffset = 0;
        }
      else if (_pendingInputOffset >= [_pendingInput length] / 2)
        {
          /* Compact geometrically, not after every partial PTY write:
           * large pastes otherwise repeatedly copy the entire tail. */
          [_pendingInput replaceBytesInRange:
                             NSMakeRange (0, _pendingInputOffset)
                                  withBytes:NULL length:0];
          _pendingInputOffset = 0;
        }
    }
  else if (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK
           && errno != EINTR)
    return NO;
  return YES;
}
#else
- (void)watchMaster:(BOOL)watch
{
}

- (void)watchMasterWrites:(BOOL)watch
{
}

- (BOOL)writePendingInput
{
  return YES;
}
#endif

- (void)sessionEnded
{
  AUTORELEASE (RETAIN (self));
  [self stop];
  _ended = YES;
  if (_closeOnExit)
    {
      [[self window] close];
      return;
    }
  [self consumeData:
            [NSLocalizedString(@"\r\n[Shell exited. Press Return to start a new shell.]\r\n", nil)
                dataUsingEncoding:NSUTF8StringEncoding]];
}

- (void)tick:(NSTimer *)timer
{
  /* Timers fire a little late or early; don't let that skip a beat. */
  NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate],
                 due = TERMINAL_TICK * 0.9;
  /* Only X11 samples the desktop behind the window. A window the server
   * blends (_windowTransparency) needs no redraw to stay see-through. */
  if (_wallpaper && !_windowTransparency && !_transparencySampleOnMoveOnly
      && now - _lastWallpaperUpdate >= _transparencySampleInterval)
    {
      [self setNeedsDisplay:YES];
    }
  if (now - _lastSessionUpdate >= due)
    {
      _lastSessionUpdate = now;
      [self updateSessionTitle];
    }
  if (now - _lastBlink >= due)
    {
      _lastBlink = now;
      [self advanceBlink];
    }
#ifndef _WIN32
  /* The PTY reaches EOF when the shell exits, unless a background job still
   * holds it open: then the reaped shell ends the session once its output
   * stops. */
  int status;
  if (_child > 0)
    {
      pid_t result = waitpid (_child, &status, WNOHANG);
      if (result == _child || (result < 0 && errno == ECHILD))
        {
          _child = -1;
          _childExited = YES;
        }
    }
  if (_childExited)
    [self poll:nil];
#endif
}

/* Read the shell's output and write pending input; the run loop calls this
 * whenever the PTY is readable, or writable while input is waiting. */
- (void)poll:(NSTimer *)timer
{
#ifndef _WIN32
  /* A byte cap alone permits expensive output to monopolize the main loop.
   * Check elapsed time between small batches; output still waiting leaves
   * the PTY readable, so the run loop comes back after serving events. */
  NSTimeInterval deadline = [NSDate timeIntervalSinceReferenceDate] + 0.004;
  char buffer[4096];
  ssize_t count;
  NSUInteger total = 0;
  BOOL finished = NO;
  while (_master >= 0 && total < 262144)
    {
      count = read (_master, buffer, sizeof (buffer));
      if (count > 0)
        {
          [self consumeData:[NSData dataWithBytes:buffer length:count]];
          total += count;
          if ([NSDate timeIntervalSinceReferenceDate] >= deadline)
            break;
        }
      else if (count < 0 && errno == EINTR)
        continue;
      else
        {
          if (count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK))
            finished = YES;
          break;
        }
    }
  if (!finished && ![self writePendingInput])
    finished = YES;
  /* Keep draining output after the shell is reaped, including output larger
   * than one read budget. */
  if (_childExited && total == 0)
    finished = YES;
  if (finished)
    {
      [self sessionEnded];
      return;
    }
  [self watchMasterWrites:[_pendingInput length] > 0];
#endif
}

- (void)restart:(id)sender
{
  if (!_directory)
    return;
  [self stop];
  NSError *error = nil;
  if (![self startInDirectory:_directory error:&error])
    [[NSAlert alertWithError:error] runModal];
}

- (BOOL)cellAtRow:(NSInteger)row column:(int)column cell:(TerminalGlyph *)cell
{
  NSInteger history = _alternateScreen ? 0 : [_history count];
  memset (cell, 0, sizeof (*cell));
  if (row < 0 || column < 0 || column >= _columns)
    return NO;
  if (row < history)
    {
      NSData *line = [_history objectAtIndex:row];
      if ((column + 1) * sizeof (*cell) > [line length])
        return NO;
      *cell = ((const TerminalGlyph *)[line bytes])[column];
      return YES;
    }
  TerminalPosition position = { (int)(row - history), column };
  return position.row < _rows
         && [_terminal getCell:cell row:position.row column:position.col];
}

- (NSString *)screenText
{
  NSMutableString *text = [NSMutableString string];
  int row, col;
  NSInteger history = _alternateScreen ? 0 : [_history count];
  for (row = 0; row < _rows; row++)
    {
      for (col = 0; col < _columns; col++)
        {
          TerminalGlyph cell;
          if ([self cellAtRow:history + row column:col cell:&cell]
              && cell.width != 0)
            [text appendString:terminal_cell_string (&cell)];
        }
      [text appendString:@"\n"];
    }
  return text;
}

- (NSColor *)color:(TerminalColor)color
{
  if (color.kind == TerminalColorDefaultForeground)
    return _foregroundColor;
  if (color.kind == TerminalColorDefaultBackground)
    return _backgroundColor;
  color = [_terminal resolvedColor:color];
  return [NSColor colorWithCalibratedRed:color.rgb.red / 255.0
                                   green:color.rgb.green / 255.0
                                    blue:color.rgb.blue / 255.0
                                   alpha:1];
}

/* Text in ANSI blue or black takes the theme's terminal colors, as in
   Terminal.app: dark blue is hard to read on the dark background. */
- (NSColor *)foregroundColor:(TerminalColor)color
{
  if (color.kind == TerminalColorIndexed && color.index < 16)
    {
      TerminalColor rgb = [_terminal resolvedColor:color];
      if (rgb.rgb.red == 0 && rgb.rgb.green == 0)
        {
          NSColor *themed = [[[GSTheme theme] colors]
              colorWithKey:rgb.rgb.blue ? @"terminalBlueColor"
                                        : @"terminalBlackColor"];
          if (themed)
            return themed;
        }
    }
  return [self color:color];
}

- (void)wallpaperWindowMoved:(NSNotification *)notification
{
  if ([notification object] == [self window] && _transparency > 0)
    [self setNeedsDisplay:YES];
}

- (void)wallpaperWindowExposed:(NSNotification *)notification
{
  if (_wallpaperWindowExposed) return;
  _wallpaperWindowExposed = YES;
  /* The first draw can precede X11 mapping and window-manager placement.
   * Discard that capture once the window is actually on screen, even when
   * sampling is restricted to movement. Later exposes retain the policy. */
  _lastWallpaperUpdate = 0;
  if (_transparency > 0)
    [self setNeedsDisplay:YES];
}

- (void)updateWallpaper
{
  if (_transparency <= 0 || ![self window]) return;
  NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
  NSPoint position = [[self window] convertBaseToScreen:
      [self convertPoint:NSZeroPoint toView:nil]];
  BOOL refresh = _transparencySampleOnMoveOnly
      ? !NSEqualPoints (position, _wallpaperPosition)
      : now - _lastWallpaperUpdate >= _transparencySampleInterval;
  /* Always capture initially; otherwise use the selected refresh policy. */
  if (_lastWallpaperUpdate == 0 || refresh)
    {
#ifdef TERMINAL_X11_RESIZE
      if ([GSServerForWindow ([self window]) respondsToSelector:
          @selector (xDisplayRootWindow)])
        [_wallpaper refreshForWindow:(unsigned long)[[self window] windowRef]];
#endif
      _lastWallpaperUpdate = [NSDate timeIntervalSinceReferenceDate];
    }
  _wallpaperPosition = position;
}

- (BOOL)drawWallpaper:(NSRect)dirty
{
  if (_transparency <= 0 || ![self window]) return NO;
  [self updateWallpaper];
  NSImage *image = [_wallpaper image];
  NSSize size = [image size];
  if (!image || size.width <= 0 || size.height <= 0) return NO;
  /* AppKit screen coordinates grow upward; X11 root coordinates grow down.
   * Small root pixmaps are tiled, just as they are on the desktop. */
  CGFloat rootX = _wallpaperPosition.x;
  CGFloat rootY = NSMaxY ([[[NSScreen screens] objectAtIndex:0] frame])
      - _wallpaperPosition.y;
  CGFloat startX = floor ((NSMinX (dirty) + rootX) / size.width) * size.width - rootX;
  CGFloat startY = floor ((NSMinY (dirty) + rootY) / size.height) * size.height - rootY;
  [NSGraphicsContext saveGraphicsState];
  NSRectClip (dirty);
  for (CGFloat y = startY; y < NSMaxY (dirty); y += size.height)
    for (CGFloat x = startX; x < NSMaxX (dirty); x += size.width)
      [image drawInRect:NSMakeRect (x, y, size.width, size.height)
              fromRect:NSZeroRect operation:NSCompositeSourceOver
              fraction:_transparency respectFlipped:YES hints:nil];
  [NSGraphicsContext restoreGraphicsState];
  return YES;
}

/* The fonts for glyphs shown without text layout: the ones layout would
 * draw with, which are the screen fonts (whole sizes) unless the view's
 * coordinates are scaled. */
- (void)preparePlainGlyphs:(NSGraphicsContext *)context
{
  NSAffineTransformStruct m = [GSCurrentCTM (context) transformStruct];
  BOOL screen = m.m11 == 1 && m.m12 == 0 && m.m21 == 0 && fabs (m.m22) == 1;
  CGFloat scale = MAX (fabs (m.m11), fabs (m.m12));
  if (scale <= 0)
    scale = 1;
  NSFont *font = screen ? [_font screenFont] : _font,
         *bold = screen ? [_boldFont screenFont] : _boldFont;
  if (!font)
    font = _font;
  if (!bold)
    bold = _boldFont;
  if (_plainFont && font == _plainFont && bold == _plainBoldFont
      && scale == _plainScale)
    return;
  ASSIGN (_plainFont, font);
  ASSIGN (_plainBoldFont, bold);
  ASSIGN (_plainGlyphs, [NSMutableData dataWithLength:0x10000]);
  ASSIGN (_plainBoldGlyphs, [NSMutableData dataWithLength:0x10000]);
  _plainScale = scale;
}

- (void)drawRect:(NSRect)dirty
{
  BOOL wallpaperDrawn;
  if (_windowTransparency)
    {
      /* Replace, not blend: the pixels take the background's alpha. */
      [[_backgroundColor colorWithAlphaComponent:1.0 - _transparency] set];
      NSRectFillUsingOperation (dirty, NSCompositeCopy);
      wallpaperDrawn = YES;
    }
  else
    {
      [_backgroundColor set];
      NSRectFill (dirty);
      wallpaperDrawn = [self drawWallpaper:dirty];
    }
  NSInteger history = _alternateScreen ? 0 : [_history count];
  NSInteger first = history - _scrollOffset;
  NSInteger low = MIN (_selectionStart, _selectionEnd),
            high = MAX (_selectionStart, _selectionEnd);
  int row, col, pass;
  NSGraphicsContext *context = [NSGraphicsContext currentContext];
  NSFont *setFont = nil;
  NSColor *setColor = nil;
  [self preparePlainGlyphs:context];
  CGFloat plainBaseline = terminal_baseline (_plainFont),
          plainBoldBaseline = terminal_baseline (_plainBoldFont);
  /* Paint backgrounds before glyphs so a wide glyph is not erased by its
   trailing cell. Clip each glyph to its terminal cell(s), not its font
   * advance. */
  int firstRow = MAX (0, (int)floor (NSMinY (dirty) / _cellHeight));
  int lastRow = MIN (_rows, (int)ceil (NSMaxY (dirty) / _cellHeight));
  int firstCol = MAX (
      0, (int)floor ((NSMinX (dirty) - [self gridX]) / _cellWidth)
             - 1);
  int lastCol
      = MIN (_columns, (int)ceil ((NSMaxX (dirty) - [self gridX])
                                  / _cellWidth));
  for (pass = 0; pass < 2; pass++)
    for (row = firstRow; row < lastRow; row++)
      {
        for (col = firstCol; col < lastCol; col++)
          {
            NSRect rect
                = NSMakeRect ([self gridX] + col * _cellWidth,
                              row * _cellHeight, _cellWidth, _cellHeight);
            TerminalGlyph cell;
            if (![self cellAtRow:first + row column:col cell:&cell])
              continue;
            NSRect paintRect = rect;
            if (pass == 1)
              paintRect.size.width *= MAX (1, cell.width);
            if (!NSIntersectsRect (paintRect, dirty)
                || ![self needsToDrawRect:paintRect])
              continue;
            NSColor *fg = [self foregroundColor:cell.fg],
                    *bg = [self color:cell.bg];
            if ((cell.attributes & TerminalReverse))
              {
                NSColor *swap = fg;
                fg = bg;
                bg = swap;
              }
            NSInteger position = (first + row) * _columns + col;
            if (low >= 0 && position >= low && position <= high)
              {
                bg = [NSColor selectedTextBackgroundColor];
                fg = [NSColor selectedTextColor];
              }
            if (pass == 0)
              {
                BOOL selected = low >= 0 && position >= low && position <= high;
                if (!(wallpaperDrawn && cell.bg.kind == TerminalColorDefaultBackground
                      && !(cell.attributes & TerminalReverse) && !selected))
                  {
                    [bg set];
                    NSRectFill (rect);
                  }
                continue;
              }
            if (cell.width == 0 || (cell.attributes & TerminalConceal)
                || ((cell.attributes & TerminalBlink) && !_blinkOn))
              continue;
            /* Blank cells still have backgrounds and decorations, but need no
             * glyph. */
            if ((cell.chars[0] == 0 || (cell.chars[0] == ' ' && !cell.chars[1]))
                && !(cell.attributes & TerminalUnderline) && !(cell.attributes & TerminalStrike))
              continue;
            NSFont *font = (cell.attributes & TerminalBold) ? _boldFont : _font;
            if ((cell.attributes & TerminalItalic))
              {
                NSFont *italic = [[NSFontManager sharedFontManager]
                    convertFont:font
                    toHaveTrait:NSItalicFontMask];
                if (italic)
                  font = italic;
              }
            /* Text layout for every cell made a full-screen program such as
             * top cost over 100 ms a refresh. Show plain glyphs directly. */
            BOOL regular = font == _font;
            NSFont *plain = regular ? _plainFont : _plainBoldFont;
            if ((regular || font == _boldFont) && cell.width == 1
                && cell.chars[0] <= 0xffff && !cell.chars[1]
                && !(cell.attributes & (TerminalUnderline | TerminalStrike))
                && terminal_plain_glyph (plain, cell.chars[0], _cellWidth,
                                         _cellHeight, _plainScale,
                                         regular ? _plainGlyphs
                                                 : _plainBoldGlyphs))
              {
                NSGlyph glyph = cell.chars[0];
                NSSize advance = NSMakeSize (_cellWidth, 0);
                if (setFont != plain)
                  {
                    [plain set];
                    setFont = plain;
                  }
                if (setColor != fg)
                  {
                    [fg set];
                    setColor = fg;
                  }
                DPSmoveto (context, rect.origin.x,
                           rect.origin.y + (regular ? plainBaseline
                                                    : plainBoldBaseline));
                GSShowGlyphsWithAdvances (context, &glyph, &advance, 1);
                DPSnewpath (context);
                continue;
              }
            NSMutableDictionary *attributes = [NSMutableDictionary
                dictionaryWithObjectsAndKeys:font, NSFontAttributeName, fg,
                                             NSForegroundColorAttributeName,
                                             nil];
            if ((cell.attributes & TerminalUnderline))
              [attributes
                  setObject:[NSNumber
                                numberWithInt:(cell.attributes & TerminalDoubleUnderline)
                                                  ? NSUnderlineStyleDouble
                                                  : NSUnderlineStyleSingle]
                     forKey:NSUnderlineStyleAttributeName];
            if ((cell.attributes & TerminalStrike))
              [attributes
                  setObject:[NSNumber numberWithInt:NSUnderlineStyleSingle]
                     forKey:NSStrikethroughStyleAttributeName];
            [NSGraphicsContext saveGraphicsState];
            NSRectClip (NSMakeRect (rect.origin.x, rect.origin.y,
                                    _cellWidth * MAX (1, cell.width),
                                    _cellHeight));
            [[terminal_cell_string (&cell)
                precomposedStringWithCanonicalMapping] drawAtPoint:rect.origin
                                                    withAttributes:attributes];
            [NSGraphicsContext restoreGraphicsState];
          }
      }
  BOOL cursorCanBlink = [self cursorCanBlink];
  if (_cursorVisible && !_scrollOffset && (!cursorCanBlink || _blinkOn))
    {
      TerminalPosition cursor;
      cursor = [_terminal cursorPosition];
      [_cursorColor set];
      NSInteger shape = _preferredCursorShape;
      if (shape == 0)
        shape = _cursorShape == TerminalCursorUnderline
                    ? 4
                    : (_cursorShape == TerminalCursorBar ? 3 : 1);
      NSRect rect
          = NSMakeRect ([self gridX] + cursor.col * _cellWidth,
                        cursor.row * _cellHeight, _cellWidth, _cellHeight);
      if (shape == 4)
        NSRectFill (
            NSMakeRect (rect.origin.x, NSMaxY (rect) - 2, _cellWidth, 2));
      else if (shape == 3)
        NSRectFill (NSMakeRect (rect.origin.x, rect.origin.y, 2, _cellHeight));
      else if (shape == 1)
        {
          NSRectFill (rect);
          TerminalGlyph cell;
          if ([_terminal getCell:&cell row:cursor.row column:cursor.col]
              && cell.width != 0 && !(cell.attributes & TerminalConceal))
            {
              NSColor *rgb = [_cursorColor
                  colorUsingColorSpaceName:NSCalibratedRGBColorSpace];
              NSColor *ink
                  = ([rgb redComponent] * 0.299 + [rgb greenComponent] * 0.587 +
                     [rgb blueComponent] * 0.114)
                            > 0.5
                        ? [NSColor blackColor]
                        : [NSColor whiteColor];
              [NSGraphicsContext saveGraphicsState];
              NSRectClip (rect);
              [terminal_cell_string (&cell)
                     drawAtPoint:rect.origin
                  withAttributes:[NSDictionary
                                     dictionaryWithObjectsAndKeys:
                                         (cell.attributes & TerminalBold) ? _boldFont : _font,
                                         NSFontAttributeName, ink,
                                         NSForegroundColorAttributeName, nil]];
              [NSGraphicsContext restoreGraphicsState];
            }
        }
      else
        NSFrameRect (rect);
    }
  if (_marked && !_scrollOffset)
    [self drawMarkedText];
  if (_showResizeIndicator || [self inLiveResize])
    {
      NSString *text = [NSString stringWithFormat:@"%d x %d", _columns, _rows];
      NSDictionary *attributes = [NSDictionary
          dictionaryWithObjectsAndKeys:[NSFont boldSystemFontOfSize:14],
                                       NSFontAttributeName,
                                       [NSColor blackColor],
                                       NSForegroundColorAttributeName, nil];
      NSSize size = [text sizeWithAttributes:attributes];
      NSRect box
          = NSMakeRect (floor (NSMidX ([self bounds]) - (size.width + 24) / 2),
                        floor (NSMidY ([self bounds]) - (size.height + 16) / 2),
                        size.width + 24, size.height + 16);
      NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:box
                                                           xRadius:6
                                                           yRadius:6];
      [[NSColor colorWithCalibratedRed:1 green:1 blue:0.85 alpha:1] set];
      [path fill];
      [[NSColor darkGrayColor] set];
      [path stroke];
      [text drawAtPoint:NSMakePoint (box.origin.x + 12, box.origin.y + 8)
          withAttributes:attributes];
    }
}

- (void)keyDown:(NSEvent *)event
{
  NSString *characters = [event characters];
  if (![characters length])
    return;
  unichar c = [characters characterAtIndex:0];
  if (_ended && (c == '\r' || c == '\n'))
    {
      [self restart:nil];
      return;
    }
  if (!_alternateScreen && ([event modifierFlags] & NSShiftKeyMask)
      && (c == NSPageUpFunctionKey || c == NSPageDownFunctionKey))
    {
      _scrollOffset = MIN (
          (NSInteger)[_history count],
          MAX (0, _scrollOffset + (c == NSPageUpFunctionKey ? _rows : -_rows)));
      [self updateScroller];
      [self setNeedsDisplay:YES];
      return;
    }
  BOOL redraw = _scrollOffset != 0 || _selectionStart >= 0;
  _scrollOffset = 0;
  _selectionStart = _selectionEnd = -1;
  _wheelRemainder = 0;
  [self updateScroller];
  if (![self composeKey:event])
    [_terminal handleKeyEvent:event];
  if (redraw)
    [self setNeedsDisplay:YES];
  else if (!_blinkOn)
    {
      TerminalPosition cursor;
      cursor = [_terminal cursorPosition];
      [self invalidateCursorAt:cursor];
    }
  _blinkOn = YES;
  _lastBlink = [NSDate timeIntervalSinceReferenceDate];
}

- (BOOL)performKeyEquivalent:(NSEvent *)event
{
  if ([[self window] firstResponder] == self
      && ([event modifierFlags] & NSControlKeyMask)
      && !([event modifierFlags] & NSCommandKeyMask))
    {
      [self keyDown:event];
      return YES;
    }
  return [super performKeyEquivalent:event];
}

- (NSInteger)positionForEvent:(NSEvent *)event
{
  NSPoint p = [self convertPoint:[event locationInWindow] fromView:nil];
  NSInteger history = _alternateScreen ? 0 : [_history count];
  int row = MIN (_rows - 1, MAX (0, (int)(p.y / _cellHeight)));
  int col
      = MIN (_columns - 1,
             MAX (0, (int)((p.x - [self gridX]) / _cellWidth)));
  return (history - _scrollOffset + row) * _columns + col;
}

- (BOOL)reportMouse:(NSEvent *)event button:(int)button pressed:(BOOL)pressed
{
  if (!_mouseReporting || ([event modifierFlags] & NSShiftKeyMask))
    return NO;
  NSPoint p = [self convertPoint:[event locationInWindow] fromView:nil];
  [_terminal mouseRow:MIN (_rows - 1, MAX (0, (int)(p.y / _cellHeight)))
               column:MIN (_columns - 1, MAX (0, (int)((p.x -
                           [self gridX]) / _cellWidth)))
               button:button pressed:pressed modifiers:[event modifierFlags]];
  return YES;
}

- (void)mouseDown:(NSEvent *)event
{
  /* A click while composing keeps what was composed. */
  if (_marked)
    {
      [self unmarkText];
      [[NSInputManager currentInputManager] markedTextAbandoned:self];
    }
  [[self window] makeFirstResponder:self];
  if ([self reportMouse:event button:1 pressed:YES])
    return;
  _selectionStart = _selectionEnd = [self positionForEvent:event];
  [self setNeedsDisplay:YES];
}

- (void)mouseDragged:(NSEvent *)event
{
  if ([self reportMouse:event button:0 pressed:NO])
    return;
  _selectionEnd = [self positionForEvent:event];
  [self setNeedsDisplay:YES];
}

- (void)mouseUp:(NSEvent *)event
{
  if (![self reportMouse:event button:1 pressed:NO])
    [self copyToPasteboard:[self selectionPasteboard]];
}

- (void)rightMouseDown:(NSEvent *)event
{
  if (![self reportMouse:event button:3 pressed:YES])
    [super rightMouseDown:event];
}

- (void)rightMouseUp:(NSEvent *)event
{
  [self reportMouse:event button:3 pressed:NO];
}

- (void)rightMouseDragged:(NSEvent *)event
{
  [self reportMouse:event button:0 pressed:NO];
}

- (void)otherMouseDown:(NSEvent *)event
{
  if (![self reportMouse:event button:2 pressed:YES])
    {
      [[self window] makeFirstResponder:self];
      [self pasteFromPasteboard:[self selectionPasteboard]];
    }
}

- (void)otherMouseUp:(NSEvent *)event
{
  [self reportMouse:event button:2 pressed:NO];
}

- (void)otherMouseDragged:(NSEvent *)event
{
  [self reportMouse:event button:0 pressed:NO];
}

- (void)mouseMoved:(NSEvent *)event
{
  [self reportMouse:event button:0 pressed:NO];
}

- (void)updateScroller
{
  NSInteger history = _alternateScreen ? 0 : [_history count];
  _scrollOffset = MIN (history, MAX (0, _scrollOffset));
  [_historyScroller
       setFloatValue:history ? 1.0 - (double)_scrollOffset / history : 1.0
      knobProportion:(double)_rows / MAX (1, history + _rows)];
  [_historyScroller setEnabled:history > 0];
}

- (void)scrollHistory:(NSScroller *)sender
{
  NSInteger history = _alternateScreen ? 0 : [_history count];
  switch ([sender hitPart])
    {
    case NSScrollerDecrementLine:
      _scrollOffset++;
      break;
    case NSScrollerIncrementLine:
      _scrollOffset--;
      break;
    case NSScrollerDecrementPage:
      _scrollOffset += MAX (1, _rows - 1);
      break;
    case NSScrollerIncrementPage:
      _scrollOffset -= MAX (1, _rows - 1);
      break;
    default:
      _scrollOffset = lround ((1.0 - [sender doubleValue]) * history);
      break;
    }
  _wheelRemainder = 0;
  [self updateScroller];
  [self setNeedsDisplay:YES];
}

- (void)scrollWheel:(NSEvent *)event
{
  if ([event deltaY] == 0)
    return;
  if ([self reportMouse:event button:[event deltaY] > 0 ? 4 : 5 pressed:YES])
    return;
  if (_alternateScreen)
    return;
  /* Preserve fractional trackpad movement instead of truncating every event. */
  _wheelRemainder += [event deltaY] * 3;
  NSInteger lines = (NSInteger)_wheelRemainder;
  _wheelRemainder -= lines;
  _scrollOffset += lines;
  [self updateScroller];
  [self setNeedsDisplay:YES];
}

- (void)selectAll:(id)sender
{
  _selectionStart = 0;
  _selectionEnd
      = ((_alternateScreen ? 0 : [_history count]) + _rows) * _columns - 1;
  [self setNeedsDisplay:YES];
}

- (NSPasteboard *)pasteboard
{
  return [NSPasteboard generalPasteboard];
}

- (NSPasteboard *)selectionPasteboard
{
  return [NSPasteboard pasteboardWithName:@"Selection"];
}

- (void)copy:(id)sender
{
  [self copyToPasteboard:[self pasteboard]];
}

- (void)copyToPasteboard:(NSPasteboard *)pasteboard
{
  if (_selectionStart < 0)
    return;
  NSInteger start = MIN (_selectionStart, _selectionEnd),
            end = MAX (_selectionStart, _selectionEnd);
  NSMutableString *result = [NSMutableString string],
                  *line = [NSMutableString string];
  NSInteger i;
  for (i = start; i <= end; i++)
    {
      TerminalGlyph cell;
      if ([self cellAtRow:i / _columns column:i % _columns cell:&cell]
          && cell.width != 0 && !(cell.attributes & TerminalWrapPadding))
        [line appendString:terminal_cell_string (&cell)];
      if (i % _columns == _columns - 1 || i == end)
        {
          TerminalGlyph last;
          BOOL wrapped = [self cellAtRow:i / _columns column:_columns - 1
                                    cell:&last]
                         && (last.attributes & TerminalSoftWrap);
          if (!wrapped || i == end)
            while ([line hasSuffix:@" "])
              [line deleteCharactersInRange:NSMakeRange ([line length] - 1, 1)];
          [result appendString:line];
          [line setString:@""];
          if (i != end && !wrapped)
            [result appendString:@"\n"];
        }
    }
  [pasteboard declareTypes:[NSArray arrayWithObject:NSStringPboardType]
                     owner:nil];
  [pasteboard setString:result forType:NSStringPboardType];
}

- (void)paste:(id)sender
{
  [self pasteFromPasteboard:[self pasteboard]];
}

- (void)pasteFromPasteboard:(NSPasteboard *)pasteboard
{
  NSString *text = [pasteboard stringForType:NSStringPboardType];
  if (![text length])
    return;
  /* Strip escape bytes so pasted text cannot terminate bracketed-paste mode. */
  text = [text stringByReplacingOccurrencesOfString:@"\033" withString:@""];
  text = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
  text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"];
  [_terminal sendString:text];
  _scrollOffset = 0;
  _wheelRemainder = 0;
  [self updateScroller];
  [self setNeedsDisplay:YES];
}

- (NSMenu *)menuForEvent:(NSEvent *)event
{
  NSMenu *menu = AUTORELEASE ([[NSMenu alloc] initWithTitle:NSLocalizedString(@"Terminal", nil)]);
  NSArray *titles = [NSArray arrayWithObjects:NSLocalizedString(@"Copy", nil), NSLocalizedString(@"Paste", nil), NSLocalizedString(@"Select All", nil),
                                              NSLocalizedString(@"Restart Terminal", nil), nil];
  SEL actions[] = { @selector (copy:), @selector (paste:),
                    @selector (selectAll:), @selector (restart:) };
  NSUInteger i;
  for (i = 0; i < [titles count]; i++)
    {
      NSMenuItem *item =
          [[NSMenuItem alloc] initWithTitle:[titles objectAtIndex:i]
                                     action:actions[i]
                              keyEquivalent:@""];
      [item setTarget:self];
      [menu addItem:item];
      RELEASE (item);
    }
  return menu;
}

/* ---- Input methods ---------------------------------------------------
   An input method (NSInputManager's, such as NBInputMethod for Japanese)
   composes text from several keys before it is sent. When one is in use,
   keys go through -interpretKeyEvents: first. What it does with one
   decides where the key goes: -insertText: with the key's own characters,
   or -doCommandBySelector:, sends the key to the terminal as before
   (so Control keys, arrows and function keys keep their escape
   sequences); marked text is the composition, drawn over the cursor;
   other text is a commit, sent as typed text. With GNUstep's own
   NSInputManager nothing changes. */

- (BOOL)composeKey:(NSEvent *)event
{
  NSInputManager *im = [NSInputManager currentInputManager];
  if (im == nil || [im isMemberOfClass:[NSInputManager class]])
    return NO;
  /* Control keys are the shell's (GNUstep's key bindings would drop most),
     but while composing, and Control-Space, the input methods' usual
     on/off key. */
  NSString *plain = [event charactersIgnoringModifiers];
  if (([event modifierFlags] & NSControlKeyMask) && !_marked
      && !([plain length] && [plain characterAtIndex:0] == ' '))
    return NO;
  NSEvent *outer = _currentKey;
  BOOL outerHandled = _keyHandled;
  _currentKey = event;
  _keyHandled = NO;
  [self interpretKeyEvents:[NSArray arrayWithObject:event]];
  _currentKey = outer;
  _keyHandled = outerHandled;
  /* The input method has it: if it called nothing back, it used the key
     itself (as its on/off key). */
  return YES;
}

- (void)insertText:(id)aString
{
  NSString *text = [aString isKindOfClass:[NSAttributedString class]]
                       ? [aString string] : aString;
  _keyHandled = YES;
  if (!_marked && _currentKey && [text isEqual:[_currentKey characters]])
    {
      [_terminal handleKeyEvent:_currentKey];
      return;
    }
  if (_marked)
    {
      DESTROY (_marked);
      [self setNeedsDisplay:YES];
    }
  if ([text length])
    [_terminal send:text];
}

- (void)doCommandBySelector:(SEL)selector
{
  _keyHandled = YES;
  if (_currentKey && !_marked)
    [_terminal handleKeyEvent:_currentKey];
}

- (void)setMarkedText:(id)aString selectedRange:(NSRange)selRange
{
  _keyHandled = YES;
  NSAttributedString *marked
      = [aString isKindOfClass:[NSAttributedString class]]
            ? [aString copy]
            : [[NSAttributedString alloc] initWithString:aString ? aString : @""];
  DESTROY (_marked);
  if ([marked length])
    {
      _marked = marked;
      _markedSelection = selRange;
    }
  else
    RELEASE (marked);
  [self setNeedsDisplay:YES];
}

- (void)setMarkedText:(id)aString
        selectedRange:(NSRange)selRange
     replacementRange:(NSRange)replacementRange
{
  [self setMarkedText:aString selectedRange:selRange];
}

- (void)unmarkText
{
  if (!_marked)
    return;
  NSString *text = AUTORELEASE ([[_marked string] copy]);
  DESTROY (_marked);
  [self setNeedsDisplay:YES];
  [_terminal send:text];
}

- (BOOL)hasMarkedText
{
  return _marked != nil;
}

- (NSRange)markedRange
{
  return _marked ? NSMakeRange (0, [_marked length]) : NSMakeRange (NSNotFound, 0);
}

- (NSRange)selectedRange
{
  return NSMakeRange (_marked ? _markedSelection.location : 0, 0);
}

- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range
{
  return nil;
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point
{
  return NSNotFound;
}

- (NSArray *)validAttributesForMarkedText
{
  return [NSArray arrayWithObjects:NSUnderlineStyleAttributeName,
                                   NSBackgroundColorAttributeName, nil];
}

- (NSInteger)conversationIdentifier
{
  return (NSInteger)self;
}

/* The cursor's cell, on the screen: the input method puts its candidate
   list under it. */
- (NSRect)firstRectForCharacterRange:(NSRange)range
{
  TerminalPosition cursor = [_terminal cursorPosition];
  NSRect r = NSMakeRect ([self gridX] + cursor.col * _cellWidth,
                         cursor.row * _cellHeight, _cellWidth, _cellHeight);
  if (![self window])
    return NSZeroRect;
  r = [self convertRect:r toView:nil];
  return [[self window] convertRectToScreen:r];
}

/* Columns a character takes: two for East Asian wide ones. */
static int
marked_char_width (unichar c)
{
  return ((c >= 0x1100 && c <= 0x115F) || (c >= 0x2E80 && c <= 0xA4CF)
          || (c >= 0xAC00 && c <= 0xD7A3) || (c >= 0xF900 && c <= 0xFAFF)
          || (c >= 0xFE30 && c <= 0xFE4F) || (c >= 0xFF00 && c <= 0xFF60)
          || (c >= 0xFFE0 && c <= 0xFFE6))
             ? 2 : 1;
}

/* The composition over the cursor, cell by cell (wrapping at the right
   edge), on the terminal's background, underlined; the part the input
   method marks thick (the segment being converted) in the selection
   colours. */
- (void)drawMarkedText
{
  TerminalPosition cursor = [_terminal cursorPosition];
  NSString *string = [_marked string];
  int col = cursor.col, row = cursor.row;
  NSUInteger i, n = [string length];
  NSColor *selBackground = [NSColor selectedTextBackgroundColor];
  NSColor *selText = [NSColor selectedTextColor];
  for (i = 0; i < n; i++)
    {
      unichar c = [string characterAtIndex:i];
      int w = marked_char_width (c);
      if (col + w > _columns)
        {
          col = 0;
          row++;
        }
      if (row >= _rows)
        break;
      NSNumber *u = [_marked attribute:NSUnderlineStyleAttributeName
                               atIndex:i
                        effectiveRange:NULL];
      BOOL focused = [u intValue] == NSUnderlineStyleThick;
      NSRect cell = NSMakeRect ([self gridX] + col * _cellWidth,
                                row * _cellHeight, w * _cellWidth, _cellHeight);
      [(focused ? selBackground : [_backgroundColor colorWithAlphaComponent:1.0]) set];
      NSRectFill (cell);
      NSColor *ink = focused ? selText : _foregroundColor;
      [NSGraphicsContext saveGraphicsState];
      NSRectClip (cell);
      [[NSString stringWithCharacters:&c length:1]
             drawAtPoint:cell.origin
          withAttributes:[NSDictionary dictionaryWithObjectsAndKeys:
                                           _font, NSFontAttributeName, ink,
                                           NSForegroundColorAttributeName, nil]];
      [NSGraphicsContext restoreGraphicsState];
      [ink set];
      NSRectFill (NSMakeRect (NSMinX (cell), NSMaxY (cell) - (focused ? 2 : 1),
                              NSWidth (cell), focused ? 2 : 1));
      col += w;
    }
}

@end
