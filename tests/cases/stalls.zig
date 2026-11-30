const suite = @import("../manager.zig");
const Manager = suite.Manager;
const expect = suite.expect;
const expectFrame = suite.expectFrame;

const Desk = struct { editor: u64, browser: u64, terminal: u64, browser_app: i32, terminal_app: i32 };

/// An editor window and a browser window share workspace 1, which shows. A terminal window is alone on workspace 2.
fn twoWorkspaces(manager: *Manager) !Desk {
    const editor_app = manager.addApp("com.example.editor");
    const browser_app = manager.addApp("com.example.browser");
    const terminal_app = manager.addApp("com.example.terminal");
    const desk: Desk = .{
        .editor = manager.addWindow(editor_app, .{ .title = "Editor" }),
        .browser = manager.addWindow(browser_app, .{ .title = "Page" }),
        .terminal = manager.addWindow(terminal_app, .{ .title = "Shell" }),
        .browser_app = browser_app,
        .terminal_app = terminal_app,
    };
    try manager.start();
    manager.tick(3);
    manager.userFocus(desk.terminal);
    manager.tick(1);
    try manager.run("send-to-workspace 2");
    manager.tick(3);
    return desk;
}

/// Alone on workspace 2, the terminal window fills the usable area inside the 8-point gap, and keys reach it.
fn expectTerminalShown(manager: *Manager, desk: Desk) !void {
    try expect(try manager.shownWorkspace() == 2, "workspace 2 to show, got workspace {d}", .{try manager.shownWorkspace()});
    try expectFrame(manager.frame(desk.terminal), .{ .left = 8, .top = 33, .width = 1424, .height = 859 }, "the terminal window on its tile");
    try expect(manager.keyboardFocus() == desk.terminal, "window {d} to have keyboard focus, got window {?d}", .{ desk.terminal, manager.keyboardFocus() });
}

pub fn @"a workspace switch shows the other workspace while an application does not answer"(manager: *Manager) !void {
    const desk = try twoWorkspaces(manager);
    manager.stallApp(desk.browser_app, 0);
    manager.tick(1);
    try manager.run("workspace 2");
    try expectTerminalShown(manager, desk);
}

pub fn @"a window whose application did not answer during a workspace switch leaves the screen once it answers"(manager: *Manager) !void {
    const desk = try twoWorkspaces(manager);
    manager.stallApp(desk.browser_app, 0);
    manager.tick(1);
    try manager.run("workspace 2");
    manager.tick(2);
    manager.resumeApp(desk.browser_app);
    manager.tick(2);
    const frame = manager.frame(desk.browser);
    try expect(manager.atCorner(desk.browser), "window {d} out of sight, got ({d}, {d}, {d}, {d})", .{ desk.browser, frame.left, frame.top, frame.width, frame.height });
}

pub fn @"a hidden window whose application did not answer during a workspace switch shows on its tile once it answers"(manager: *Manager) !void {
    const desk = try twoWorkspaces(manager);
    manager.stallApp(desk.terminal_app, 0);
    manager.tick(1);
    try manager.run("workspace 2");
    manager.tick(2);
    manager.resumeApp(desk.terminal_app);
    manager.tick(2);
    try expectFrame(manager.frame(desk.terminal), .{ .left = 8, .top = 33, .width = 1424, .height = 859 }, "the terminal window on its tile");
}

pub fn @"a workspace switch shows the other workspace when an application stops answering after the last scan"(manager: *Manager) !void {
    const desk = try twoWorkspaces(manager);
    manager.stallApp(desk.browser_app, 0);
    try manager.run("workspace 2");
    try expectTerminalShown(manager, desk);
}

/// The browser answers the manager's first frame read during the switch and no request after it.
pub fn @"a workspace switch shows the other workspace when an application stops answering partway through it"(manager: *Manager) !void {
    const desk = try twoWorkspaces(manager);
    manager.stallApp(desk.browser_app, 1);
    try manager.run("workspace 2");
    try expectTerminalShown(manager, desk);
}
