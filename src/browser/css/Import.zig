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

//! The parts of an `@import` rule.
//!
//! See https://drafts.csswg.org/css-cascade-5/#at-import

const std = @import("std");

const supports = @import("supports.zig");
const escape = @import("escape.zig");
const CssParser = @import("Parser.zig");
const Tokenizer = @import("Tokenizer.zig");

const Allocator = std.mem.Allocator;

const Import = @This();

/// The url's source, escapes and all
url: []const u8,
/// Null without `layer`, empty for an anonymous one
layer: ?[]const u8 = null,
/// What's between the parentheses of `supports()`
condition: ?[]const u8 = null,
/// A media query list, empty when there's none
media: []const u8 = "",

/// `text` is the whole rule, as RuleStore keeps it. Null when it's invalid.
/// The parts are slices of `text`.
pub fn parse(text: []const u8) ?Import {
    if (std.mem.endsWith(u8, text, "}")) {
        // it has a block
        return null;
    }
    var prelude = CssParser.atRulePrelude(text);
    if (std.mem.endsWith(u8, prelude, ";")) {
        prelude = prelude[0 .. prelude.len - 1];
    }

    var tokenizer: Tokenizer = .{ .input = prelude };
    var self: Import = .{ .url = switch (nextToken(&tokenizer) orelse return null) {
        .string, .url => |raw| raw,
        .function => |name| blk: {
            if (std.ascii.eqlIgnoreCase(name, "url") == false and std.ascii.eqlIgnoreCase(name, "src") == false) {
                return null;
            }
            const raw = switch (nextToken(&tokenizer) orelse return null) {
                .string => |raw| raw,
                else => return null,
            };
            const close = nextToken(&tokenizer) orelse break :blk raw;
            if (close != .close_parenthesis) {
                return null;
            }
            break :blk raw;
        },
        else => return null,
    } };

    var probe = tokenizer;
    if (nextToken(&probe)) |token| switch (token) {
        .ident => |name| if (std.ascii.eqlIgnoreCase(name, "layer")) {
            self.layer = "";
            tokenizer = probe;
        },
        .function => |name| if (std.ascii.eqlIgnoreCase(name, "layer")) {
            const name_list = arguments(&probe);
            // `layer()` is left to the media query, which it makes invalid
            if (name_list.len != 0) {
                self.layer = name_list;
                tokenizer = probe;
            }
        },
        else => {},
    };

    probe = tokenizer;
    if (nextToken(&probe)) |token| switch (token) {
        .function => |name| if (std.ascii.eqlIgnoreCase(name, "supports")) {
            self.condition = arguments(&probe);
            tokenizer = probe;
        },
        else => {},
    };

    self.media = std.mem.trim(u8, prelude[tokenizer.position..], &std.ascii.whitespace);
    return self;
}

/// The url, its escapes resolved.
pub fn href(self: *const Import, arena: Allocator) ![]const u8 {
    var buf: std.Io.Writer.Allocating = .init(arena);
    try escape.writeUnescaped(self.url, &buf.writer);
    return buf.written();
}

/// Whether its `supports()` holds: a condition, or a bare declaration.
pub fn supported(self: *const Import, arena: Allocator) bool {
    const condition = self.condition orelse return true;
    const wrapped = std.mem.concat(arena, u8, &.{ "(", condition, ")" }) catch return false;
    return supports.rule(arena, wrapped);
}

/// Whether a sheet starting with `text` can have an @import that applies: only
/// @charset and @layer statements can precede one. Null when `text` is only
/// whitespace and comments. Reads a single token of the others.
pub fn canFollow(text: []const u8) ?bool {
    var tokenizer: Tokenizer = .{ .input = text };
    return switch (nextToken(&tokenizer) orelse return null) {
        .at_keyword => |name| for ([_][]const u8{ "import", "charset", "layer" }) |keyword| {
            if (std.ascii.eqlIgnoreCase(name, keyword)) {
                break true;
            }
        } else false,
        else => false,
    };
}

// The next token that isn't whitespace or a comment.
fn nextToken(tokenizer: *Tokenizer) ?Tokenizer.Token {
    while (tokenizer.next()) |token| {
        switch (token) {
            .white_space, .comment => {},
            else => return token,
        }
    }
    return null;
}

// What's up to the `)` of the function just opened, which is consumed.
fn arguments(tokenizer: *Tokenizer) []const u8 {
    const start = tokenizer.position;
    var end = tokenizer.input.len;
    var depth: usize = 1;
    while (tokenizer.next()) |token| {
        switch (token) {
            .function, .parenthesis_block => depth += 1,
            .close_parenthesis => {
                depth -= 1;
                if (depth == 0) {
                    end = tokenizer.position - 1;
                    break;
                }
            },
            else => {},
        }
    }
    return std.mem.trim(u8, tokenizer.input[start..end], &std.ascii.whitespace);
}

const testing = @import("../../testing.zig");
test "css Import: parse" {
    const cases = [_]struct { []const u8, Import }{
        .{ "@import \"a.css\";", .{ .url = "a.css" } },
        .{ "@import 'a.css'", .{ .url = "a.css" } },
        .{ "@IMPORT url(a.css);", .{ .url = "a.css" } },
        .{ "@import url( 'a;b.css' ) ;", .{ .url = "a;b.css" } },
        .{ "@import/**/\"a.css\"/**/print;", .{ .url = "a.css", .media = "/**/print" } },
        .{ "@import\"a.css\"screen and (min-width:1px),print;", .{ .url = "a.css", .media = "screen and (min-width:1px),print" } },
        .{ "@import \"a.css\" layer;", .{ .url = "a.css", .layer = "" } },
        .{ "@import \"a.css\"layer( a.b )screen;", .{ .url = "a.css", .layer = "a.b", .media = "screen" } },
        .{ "@import \"a.css\" layer();", .{ .url = "a.css", .media = "layer()" } },
        .{ "@import \"a.css\" supports(not (x: y)) print;", .{ .url = "a.css", .condition = "not (x: y)", .media = "print" } },
        .{ "@import url(a.css) layer(a) supports(display: grid);", .{ .url = "a.css", .layer = "a", .condition = "display: grid" } },
    };
    for (cases) |case| {
        const actual = Import.parse(case[0]) orelse return error.InvalidImport;
        try std.testing.expectEqualDeep(case[1], actual);
    }

    for ([_][]const u8{ "@import;", "@import a.css;", "@import foo(\"a.css\");", "@import url(\"a\" b);", "@import \"a.css\" {}" }) |text| {
        try testing.expectEqual(true, Import.parse(text) == null);
    }
}

test "css Import: canFollow" {
    try testing.expectEqual(null, Import.canFollow(" /* @import */ \n"));
    try testing.expectEqual(true, Import.canFollow("/* a */ @import 'a';"));
    try testing.expectEqual(true, Import.canFollow("@Layer a;"));
    try testing.expectEqual(false, Import.canFollow("@media print {}"));
    try testing.expectEqual(false, Import.canFollow(".a {} @import 'a';"));
}
