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
