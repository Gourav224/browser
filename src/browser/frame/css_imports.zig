// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

// Fetches what the @import rules of a sheet name. Like a <link>'s sheet, they
// load synchronously. The imported sheets go in CSSStyleSheet._imports, where
// the cascade finds them: StyleManager itself never fetches.

const std = @import("std");
const lp = @import("lightpanda");

const URL = @import("../URL.zig");
const Frame = @import("../Frame.zig");
const Import = @import("../css/Import.zig");
const StyleManager = @import("../StyleManager.zig");

const Element = @import("../webapi/Element.zig");
const CSSStyleSheet = @import("../webapi/css/CSSStyleSheet.zig");

const log = lp.log;
const Style = Element.Html.Style;

// For one <link> or <style>, nested imports included. Cycles are cut, but n
// sheets that all import each other still make n! paths.
const MAX_IMPORTS = 128;

pub const State = struct {
    // Connected <style>s whose text changed
    queued: std.ArrayList(*Style) = .empty,
};

/// Loads the imports `sheet`, a <link>'s or a <style>'s, doesn't have yet.
/// False when one failed: the others and the sheet's own rules still apply.
pub fn load(frame: *Frame, sheet: *CSSStyleSheet) !bool {
    const arena = try frame.getArena("css_imports.load");
    defer arena.release();

    const pending = try sheet.pendingImports(arena.allocator());
    if (pending.len == 0) {
        return true;
    }

    if (frame._session.load_resources.stylesheet == false) {
        frame.page.status.noteSkipped(.stylesheet);
        return true;
    }

    // See Frame.loadExternalStylesheet
    const sm = &frame._script_manager.base;
    const was_evaluating = sm.is_evaluating;
    sm.is_evaluating = true;
    defer sm.endEvaluationWindow(was_evaluating);

    var loader: Loader = .{ .frame = frame };
    defer sheet.rulesModified(frame);
    const base = if (sheet._href) |href| try arena.allocator().dupeSentinel(u8, href, 0) else frame.base();
    try loader.loadAll(sheet, pending, .{ .url = base });
    return loader.failed == false;
}

/// Loads them from a task: a <style>'s text changes in the middle of a DOM
/// mutation, where a fetch can't run.
pub fn queue(frame: *Frame, style: *Style) !void {
    const queued = &frame._css_imports.queued;
    if (std.mem.findScalar(*Style, queued.items, style) != null) {
        return;
    }
    try queued.append(frame.page_arena, style);
    if (queued.items.len > 1) {
        return;
    }
    errdefer queued.clearRetainingCapacity();
    try frame.js.scheduler.add(frame, struct {
        fn run(ctx: *anyopaque) !?u32 {
            loadQueued(@ptrCast(@alignCast(ctx)));
            return null;
        }
    }.run, 0, .{ .name = "css_imports.loadQueued" });
}

pub fn loadQueued(frame: *Frame) void {
    // One queued during a fetch is another task's
    const queued = frame._css_imports.queued;
    frame._css_imports.queued = .empty;
    for (queued.items) |style| {
        if (frame.isGoingAway()) {
            return;
        }
        if (style.asNode().ownerFrame(frame) != frame) {
            continue;
        }
        _ = style.loadImports(frame) catch |err| {
            log.err(.browser, "style imports", .{ .err = err });
        };
    }
}

const Loader = struct {
    frame: *Frame,
    remaining: usize = MAX_IMPORTS,
    // An import failed, however deep
    failed: bool = false,

    // The sheet being loaded, then those that import it
    const Chain = struct {
        url: [:0]const u8,
        depth: u8 = 0,
        parent: ?*const Chain = null,

        fn contains(self: *const Chain, url: []const u8) bool {
            var current: ?*const Chain = self;
            while (current) |chain| : (current = chain.parent) {
                if (std.mem.eql(u8, chain.url, url)) {
                    return true;
                }
            }
            return false;
        }
    };

    fn loadAll(self: *Loader, sheet: *CSSStyleSheet, pending: []const CSSStyleSheet.PendingImport, chain: Chain) error{OutOfMemory}!void {
        for (pending) |import| {
            if (self.frame.isGoingAway()) {
                return;
            }
            const imported = self.loadOne(import.text, &chain) catch |err| blk: {
                log.debug(.http, "css import", .{ .err = err, .rule = import.text, .sheet = chain.url });
                self.failed = true;
                break :blk null;
            };
            // The fetch can run script, which can have changed the sheet
            try sheet.setImport(import.id, imported, self.frame);
        }
    }

    // Null when there's nothing to load
    fn loadOne(self: *Loader, text: []const u8, chain: *const Chain) anyerror!?*CSSStyleSheet {
        const frame = self.frame;
        const import = Import.parse(text) orelse return null;

        const arena = try frame.getArena("css_imports.loadOne");
        defer arena.release();
        const allocator = arena.allocator();

        if (import.supported(allocator) == false) {
            return null;
        }

        const href = try import.href(allocator);
        if (href.len == 0) {
            return null;
        }
        const url = try URL.resolve(allocator, chain.url, href, .{ .encoding = frame.charset });
        if (chain.contains(url)) {
            // A cycle
            return null;
        }
        // The cascade doesn't read deeper
        if (self.remaining == 0 or chain.depth >= StyleManager.MAX_AT_RULE_NESTING) {
            return error.TooManyImports;
        }
        self.remaining -= 1;

        const sheet = blk: {
            var fetched = try frame.fetchStylesheet(allocator, url);
            defer fetched.deinit();
            const sheet = try CSSStyleSheet.initImported(try frame.page_arena.dupe(u8, url), frame);
            try sheet.replaceRules(fetched.text, frame);
            break :blk sheet;
        };

        const pending = try sheet.pendingImports(allocator);
        try self.loadAll(sheet, pending, .{ .url = url, .depth = chain.depth + 1, .parent = chain });
        return sheet;
    }
};
