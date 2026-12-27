/* Internal test-only seams for `pkg/ui_desktop/mac/desktop_mac_tests.m`.
 * Compiled only when `-DBLOOD_UI_DESKTOP_TESTING` is defined; not part of `desktop_abi.h`.
 */
#ifndef BLOOD_UI_DESKTOP_MAC_TEST_HOOKS_H
#define BLOOD_UI_DESKTOP_MAC_TEST_HOOKS_H

#ifdef BLOOD_UI_DESKTOP_TESTING

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <stdint.h>

/* Overrides `[UNUserNotificationCenter currentNotificationCenter]` (including `nil`). */
void blood_ui_desktop_test_set_notification_center(id _Nullable center);
/* -1 = use real `[NSBundle mainBundle]` check, 0 = false, 1 = true. */
void blood_ui_desktop_test_set_has_bundle(int state);
/* -1 = use real `NSApp != nil` check, 0 = false, 1 = true. */
void blood_ui_desktop_test_set_has_app(int state);
/* -1 = use real `[NSApp isHidden]` check, 0 = false, 1 = true. */
void blood_ui_desktop_test_set_app_hidden(int state);
/* -1 = use production default timeout; >= 0 = bounded wait in nanoseconds. */
void blood_ui_desktop_test_set_delegate_install_timeout_ns(int64_t timeout_ns);
/* Number of main-queue delegate-install blocks dispatched since the last reset. */
uint64_t blood_ui_desktop_test_delegate_install_dispatches(void);
/* Overrides `[NSPasteboard generalPasteboard]` (including `nil`). */
void blood_ui_desktop_test_set_pasteboard(id _Nullable pasteboard);
/* Overrides `[[NSWorkspace sharedWorkspace] openURL:]`; pass NULL to restore the real opener. */
void blood_ui_desktop_test_set_url_opener(BOOL (^ _Nullable opener)(NSURL * _Nonnull url));
/* Overrides `[[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:]`; pass NULL to restore the real revealer. */
void blood_ui_desktop_test_set_file_revealer(void (^ _Nullable revealer)(NSURL * _Nonnull url));
/* Overrides `[NSOpenPanel openPanel]` / `[NSSavePanel savePanel]`; pass NULL to restore real panels. */
void blood_ui_desktop_test_set_open_panel_factory(id _Nullable (^ _Nullable factory)(void));
void blood_ui_desktop_test_set_save_panel_factory(id _Nullable (^ _Nullable factory)(void));
/* Overrides `blood_mac_nswindow(host)` resolution; pass NULL to restore the weak/strong symbol call. */
void blood_ui_desktop_test_set_window_resolver(id _Nullable (^ _Nullable resolver)(uint64_t host));
/* Overrides the sheet modal event pump (`nextEventMatchingMask:`, `sendEvent:`, `updateWindows`,
 * wakeup/repost `postEvent:atStart:YES`, and `NSBeep`) for headless sheet tests. */
void blood_ui_desktop_test_set_sheet_pump_hooks(
    NSEvent * _Nullable (^ _Nullable next_event)(void),
    void (^ _Nullable send_event)(NSEvent * _Nonnull ev),
    void (^ _Nullable update_windows)(void),
    void (^ _Nullable post_wakeup)(void),
    void (^ _Nullable repost_event)(NSEvent * _Nonnull ev),
    void (^ _Nullable beep)(void)
);
/* Resets notification auth state, delegate, click queue, result slots, and test hooks.
 * Must be called on the main thread when no other thread is calling into `desktop_mac.m`.
 */
void blood_ui_desktop_test_reset(void);

#endif /* BLOOD_UI_DESKTOP_TESTING */

#endif /* BLOOD_UI_DESKTOP_MAC_TEST_HOOKS_H */
