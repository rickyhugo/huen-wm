# macOS integration limits

huen-wm targets normal SIP-enabled macOS installations.
Its core window operations use public Accessibility APIs.

## Window control

Accessibility lets a process enumerate application windows and request changes to their position, size, and focus.
Applications can reject these requests or enforce minimum sizes.
A successful request does not prove that the resulting frame matches the requested frame.

The native adapter retains Accessibility objects and assigns internal window identities.
Accessibility has no public link from a window to its WindowServer window ID.
Without that link, a window can be matched to WindowServer's on-screen list only by frame, and windows of one application that share a frame cannot be told apart.
The adapter therefore reads each window's ID once with the private `_AXUIElementGetWindow`.
The function works with SIP enabled, and yabai, AeroSpace, Amethyst, and Rectangle depend on it.

Activating an application through public API brings its windows forward.
Hover focus must not, or a floating window that the pointer leaves goes behind the tile it crosses.
The adapter therefore makes the hovered application frontmost and its window key with the private SkyLight functions `_SLPSSetFrontProcessWithOptions` and `SLPSPostEventRecordTo`, as yabai's autofocus does.
They work with SIP enabled.
The adapter loads them at run time and raises the window when they are missing.
These three are the only private functions the manager calls.

## Workspaces

huen-wm workspaces are separate from native macOS Spaces.
Inactive windows need a reversible visibility strategy.
Application hiding is unsuitable because it hides every window in an application.

[AeroSpace documents offscreen workspace emulation](https://nikitabobko.github.io/AeroSpace/guide#emulation-of-virtual-workspaces).
That approach has display-layout and Mission Control limitations.
Recovery and restoration must be part of the workspace implementation.

## Appearance

Hyprland controls composition on Wayland.
huen-wm requests window changes from other applications on macOS.
Repeated Accessibility writes do not provide compositor-level animation guarantees.

Public AppKit panels can draw borders.
Their stacking, fullscreen behavior, and synchronization need native verification.
Arbitrary application blur, opacity, and corner clipping are outside this implementation's public API contract.

## Coordinates

Use points for layout.
Convert AppKit coordinates to Accessibility coordinates in the native adapter.
Use the menu-bar display as the coordinate reference, including displays with negative origins.

[NSScreen.visibleFrame](https://developer.apple.com/documentation/appkit/nsscreen/visibleframe) excludes occupied Dock and menu-bar areas.
Refresh that frame when the display environment changes.

## Sources

- [Hyprland README](https://raw.githubusercontent.com/hyprwm/Hyprland/main/README.md).
- [AeroSpace README](https://raw.githubusercontent.com/nikitabobko/AeroSpace/main/README.md).
- Installed macOS SDK headers for `AXUIElement`, `AXAttributeConstants`, `AXNotificationConstants`, `CarbonEvents`, `NSScreen`, and `NSWindow`.
