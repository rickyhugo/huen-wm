const suite = @import("../manager.zig");
const Manager = suite.Manager;
const expect = suite.expect;

pub fn @"switching to an empty workspace leaves no window with keyboard focus"(manager: *Manager) !void {
    const browser = manager.addApp("com.example.browser");
    _ = manager.addWindow(browser, .{ .title = "Page" });
    try manager.start();
    manager.tick(3);
    try manager.run("workspace 2");
    manager.tick(3);
    try expect(manager.keyboardFocus() == null, "no window to have keyboard focus, got window {?d}", .{manager.keyboardFocus()});
}

pub fn @"send-to-workspace gives keyboard focus to the window left on the shown workspace"(manager: *Manager) !void {
    const editor = manager.addApp("com.example.editor");
    const terminal = manager.addApp("com.example.terminal");
    const kept = manager.addWindow(editor, .{ .title = "Kept" });
    const sent = manager.addWindow(terminal, .{ .title = "Sent" });
    try manager.start();
    manager.tick(3);
    manager.userFocus(sent);
    manager.tick(2);
    try manager.run("send-to-workspace 2");
    manager.tick(3);
    try expect(manager.keyboardFocus() == kept, "window {d} to have keyboard focus, got window {?d}", .{ kept, manager.keyboardFocus() });
}

/// macOS hands focus to the application's other window, which is on workspace 2.
pub fn @"closing the last window of a workspace gives no window on a hidden workspace keyboard focus"(manager: *Manager) !void {
    const browser = manager.addApp("com.example.browser");
    const closed = manager.addWindow(browser, .{ .title = "Closed" });
    const elsewhere = manager.addWindow(browser, .{ .title = "Elsewhere" });
    try manager.start();
    manager.tick(3);
    manager.userFocus(elsewhere);
    manager.tick(2);
    try manager.run("send-to-workspace 2");
    manager.tick(3);
    manager.userFocus(closed);
    manager.tick(2);
    manager.closeWindow(closed);
    manager.tick(5);
    try expect(manager.keyboardFocus() == null, "no window to have keyboard focus, got window {?d}", .{manager.keyboardFocus()});
}

/// The user switches to the browser, as with Command-Tab, while its only window is on the hidden workspace 1.
pub fn @"switching to an application from an empty workspace shows its workspace when focus_on_activate is on"(manager: *Manager) !void {
    manager.world.config.focus_on_activate = true;
    const browser = manager.addApp("com.example.browser");
    const page = manager.addWindow(browser, .{ .title = "Page" });
    try manager.start();
    manager.tick(3);
    try manager.run("workspace 2");
    manager.elapse(1.5);
    manager.userFocus(page);
    manager.tick(5);
    try expect(try manager.shownWorkspace() == 1, "workspace 1 to show, got workspace {d}", .{try manager.shownWorkspace()});
    try expect(manager.keyboardFocus() == page, "window {d} to have keyboard focus, got window {?d}", .{ page, manager.keyboardFocus() });
}

pub fn @"a popover keeps keyboard focus while the pointer crosses another window"(manager: *Manager) !void {
    const browser = manager.addApp("com.example.browser");
    const editor = manager.addApp("com.example.editor");
    const page = manager.addWindow(browser, .{ .title = "Page" });
    const code = manager.addWindow(editor, .{ .title = "Code" });
    try manager.start();
    manager.tick(3);
    manager.userFocus(page);
    manager.movePointer(manager.frame(page).left + 20, manager.frame(page).top + 20);
    manager.tick(3);
    manager.openPopover();
    manager.tick(2);
    manager.movePointer(manager.frame(code).left + 20, manager.frame(code).top + 20);
    manager.tick(2);
    manager.movePointer(manager.frame(code).left + 40, manager.frame(code).top + 40);
    manager.elapse(1);
    try expect(manager.world.popover != null, "the popover to keep keyboard focus, got window {?d}", .{manager.keyboardFocus()});
}

pub fn @"the window under the pointer takes keyboard focus once the popover closes"(manager: *Manager) !void {
    const browser = manager.addApp("com.example.browser");
    const editor = manager.addApp("com.example.editor");
    const page = manager.addWindow(browser, .{ .title = "Page" });
    const code = manager.addWindow(editor, .{ .title = "Code" });
    try manager.start();
    manager.tick(3);
    manager.userFocus(page);
    manager.movePointer(manager.frame(page).left + 20, manager.frame(page).top + 20);
    manager.tick(3);
    manager.openPopover();
    manager.tick(2);
    manager.movePointer(manager.frame(code).left + 20, manager.frame(code).top + 20);
    manager.tick(2);
    manager.closePopover();
    manager.elapse(1);
    manager.movePointer(manager.frame(code).left + 40, manager.frame(code).top + 40);
    manager.tick(3);
    try expect(manager.keyboardFocus() == code, "window {d} to have keyboard focus, got window {?d}", .{ code, manager.keyboardFocus() });
}

pub fn @"a floating window that opens away from the pointer keeps keyboard focus until the pointer has been inside it"(manager: *Manager) !void {
    manager.world.config.rules = &.{.{ .bundle = "com.example.dialog", .floating = true }};
    const editor = manager.addApp("com.example.editor");
    const prompt = manager.addApp("com.example.dialog");
    const code = manager.addWindow(editor, .{ .title = "Code" });
    try manager.start();
    manager.tick(3);
    manager.movePointer(100, 100);
    manager.tick(3);
    const dialog = manager.addWindow(prompt, .{ .title = "Sign in", .frame = .{ .left = 500, .top = 300, .width = 400, .height = 300 } });
    manager.tick(3);
    manager.movePointer(150, 120);
    manager.elapse(1);
    try expect(manager.keyboardFocus() == dialog, "window {d} to keep keyboard focus while the pointer crosses window {d}, got window {?d}", .{ dialog, code, manager.keyboardFocus() });
    manager.movePointer(700, 450);
    manager.tick(3);
    manager.movePointer(100, 100);
    manager.tick(3);
    try expect(manager.keyboardFocus() == code, "window {d} to take keyboard focus after the pointer left window {d}, got window {?d}", .{ code, dialog, manager.keyboardFocus() });
}

pub fn @"a window in native fullscreen takes keyboard focus without a transition error"(manager: *Manager) !void {
    const editor = manager.addApp("com.example.editor");
    const player = manager.addApp("com.example.player");
    const code = manager.addWindow(editor, .{ .title = "Code" });
    const video = manager.addWindow(player, .{ .title = "Video" });
    try manager.start();
    manager.tick(3);
    manager.userFocus(code);
    manager.tick(2);
    manager.enterNativeFullscreen(video);
    manager.tick(3);
    const status = try manager.parse(suite.Status, "status");
    try expect(status.transition_error == null, "no transition error, got {?s}", .{status.transition_error});
}

pub fn @"a window that leaves native fullscreen gets keyboard focus when its workspace shows again"(manager: *Manager) !void {
    const editor = manager.addApp("com.example.editor");
    const player = manager.addApp("com.example.player");
    const code = manager.addWindow(editor, .{ .title = "Code" });
    const video = manager.addWindow(player, .{ .title = "Video" });
    try manager.start();
    manager.tick(3);
    manager.userFocus(code);
    manager.tick(2);
    manager.enterNativeFullscreen(video);
    manager.tick(3);
    manager.exitNativeFullscreen(video);
    manager.tick(3);
    try manager.run("workspace 2");
    manager.tick(3);
    try manager.run("workspace 1");
    manager.tick(3);
    try expect(manager.keyboardFocus() == video, "window {d} to have keyboard focus, got window {?d}", .{ video, manager.keyboardFocus() });
}
