//! Legacy CLI entry point for the knowledge graph tool.
//!
//! This file predates `li.zig` and exposes a simpler subcommand surface
//! without workspace discovery.  It accepts a `kb_dir` argument on every
//! call instead of resolving a `.li/` root automatically.
//!
//! Subcommands: scan, export, path, clusters, gc, similar, suggest, visualize.
//!
//! Prefer `li.zig` for new development; this file is retained for
//! compatibility with existing scripts.
const std = @import("std");

const cache = @import("cache.zig");
const graph = @import("graph.zig");
const parser = @import("parser.zig");

fn ensureNodeMtime(allocator: std.mem.Allocator, node: *parser.Node, mtime: i128) !void {
    // Do not clobber a user-supplied `mtime:` frontmatter value.
    if (node.metadata.contains("mtime")) return;

    const mtime_ms = @divTrunc(mtime, 1000000);
    const mtime_str = try std.fmt.allocPrint(allocator, "{d}", .{mtime_ms});

    const key = try allocator.dupe(u8, "mtime");
    errdefer allocator.free(key);

    try node.metadata.put(key, mtime_str);
}

/// True when any path segment is hidden (starts with '.').
fn isHiddenPath(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len > 0 and seg[0] == '.') return true;
    }
    return false;
}

/// Current UTC date as "YYYY-MM-DD" for export headers.
fn currentDateStr(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    const secs = std.Io.Timestamp.now(io, .real).toSeconds();
    const epoch_day = (std.time.epoch.EpochSeconds{ .secs = @intCast(secs) }).getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        @as(u64, @intFromEnum(month_day.month) + 1),
        @as(u64, month_day.day_index + 1),
    });
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var kb_graph = graph.Graph.init(allocator);
    defer kb_graph.deinit();

    var kb_parser = parser.Parser.init(allocator, init.io);

    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len < 3) {
        std.debug.print(
            \\Usage:
            \\  {s} scan <kb_dir> [--tag <tag>] [--status <status>]
            \\  {s} export <kb_dir> [--tag <tag>] [--status <status>]
            \\  {s} path <kb_dir> <start_node> <end_node>
            \\  {s} clusters <kb_dir>
            \\  {s} gc <kb_dir> [--threshold <n>]
            \\  {s} similar <kb_dir> <node_title>
            \\  {s} suggest <kb_dir> [--threshold <0.1>]
            \\  {s} visualize <kb_dir>
            \\
        , .{ args[0], args[0], args[0], args[0], args[0], args[0], args[0], args[0] });
        return;
    }

    const mode = args[1];
    const kb_dir_path = args[2];

    // Flag parsing (Global)
    var filter_tag: ?[]const u8 = null;
    var filter_status: ?[]const u8 = null;

    var arg_i: usize = 3;
    while (arg_i < args.len) : (arg_i += 1) {
        if (std.mem.eql(u8, args[arg_i], "--tag") and arg_i + 1 < args.len) {
            filter_tag = args[arg_i + 1];
            arg_i += 1;
        } else if (std.mem.eql(u8, args[arg_i], "--status") and arg_i + 1 < args.len) {
            filter_status = args[arg_i + 1];
            arg_i += 1;
        }
    }

    var kb_dir = try std.Io.Dir.cwd().openDir(init.io, kb_dir_path, .{ .iterate = true });
    defer kb_dir.close(init.io);

    var kb_cache = cache.Cache.init(allocator);
    defer kb_cache.deinit();
    const cache_path = try std.fs.path.join(allocator, &[_][]const u8{ kb_dir_path, "cache.json" });
    defer allocator.free(cache_path);
    kb_cache.load(init.io, cache_path) catch |err| {
        std.debug.print("Note: Could not load {s}: {any}. Starting fresh.\n", .{ cache_path, err });
    };

    var new_cache = cache.Cache.init(allocator);
    defer new_cache.deinit();

    var walker = try kb_dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(init.io)) |entry| {
        if (isHiddenPath(entry.path)) continue;
        const is_supported = std.mem.endsWith(u8, entry.basename, ".md") or
            std.mem.endsWith(u8, entry.basename, ".org") or
            std.mem.endsWith(u8, entry.basename, ".txt") or
            std.mem.endsWith(u8, entry.basename, ".pdf");
        if (entry.kind == .file and is_supported) {
            const absolute_path = try std.fs.path.join(allocator, &[_][]const u8{ kb_dir_path, entry.path });
            defer allocator.free(absolute_path);

            const stat = kb_dir.statFile(init.io, entry.path, .{}) catch |err| {
                std.debug.print("Warning: skipping {s}: {any}\n", .{ entry.path, err });
                continue;
            };
            const mtime = @as(i128, stat.mtime.toNanoseconds());

            var cached_entry: ?*cache.CacheEntry = null;
            if (kb_cache.entries.getPtr(absolute_path)) |cached| {
                if (cached.mtime == mtime) {
                    cached_entry = cached;
                } else {
                    const hash = calculateHash(init.io, absolute_path) catch |err| {
                        std.debug.print("Warning: skipping {s}: {any}\n", .{ entry.path, err });
                        continue;
                    };
                    if (std.mem.eql(u8, &hash, &cached.hash)) {
                        cached_entry = cached;
                        // Still update mtime so we skip hashing next time
                        cached_entry.?.*.mtime = mtime;
                    }
                }
            }

            if (cached_entry) |ce| {
                try ensureNodeMtime(allocator, &ce.node, mtime);
                try kb_graph.addNode(try ce.node.clone(allocator));
                // Add to new cache
                const new_node_copy = try ce.node.clone(allocator);
                try new_cache.entries.put(try allocator.dupe(u8, absolute_path), .{
                    .mtime = ce.mtime,
                    .hash = ce.hash,
                    .node = new_node_copy,
                });
            } else {
                var node = kb_parser.parseFile(absolute_path) catch |err| {
                    std.debug.print("Warning: skipping {s}: {any}\n", .{ entry.path, err });
                    continue;
                };
                const hash = calculateHash(init.io, absolute_path) catch |err| {
                    node.deinit(allocator);
                    std.debug.print("Warning: skipping {s}: {any}\n", .{ entry.path, err });
                    continue;
                };

                try ensureNodeMtime(allocator, &node, mtime);
                // Add a clone to the graph because new_cache will own the 'node' struct
                try kb_graph.addNode(try node.clone(allocator));

                try new_cache.entries.put(try allocator.dupe(u8, absolute_path), .{
                    .mtime = mtime,
                    .hash = hash,
                    .node = node, // ownership transferred to new_cache
                });
            }
        }
    }

    try new_cache.save(init.io, cache_path);

    try kb_graph.resolveBacklinks();
    var pr_scores = try kb_graph.computePageRank(10);
    defer pr_scores.deinit();

    if (std.mem.eql(u8, mode, "export")) {
        var bundle = std.Io.Writer.Allocating.init(allocator);
        defer bundle.deinit();

        const today = try currentDateStr(allocator, init.io);
        defer allocator.free(today);
        try bundle.writer.print("# LLM Knowledge Bundle\nGenerated on: {s}\n", .{today});
        if (filter_tag) |t| try bundle.writer.print("Filter Tag: {s}\n", .{t});
        if (filter_status) |s| try bundle.writer.print("Filter Status: {s}\n", .{s});
        try bundle.writer.print("\n", .{});

        var iter = kb_graph.nodes.iterator();
        while (iter.next()) |entry| {
            const node = entry.value_ptr;

            // Check filters
            if (filter_tag) |t| {
                var found_tag = false;
                for (node.tags.items) |tag| {
                    if (std.mem.eql(u8, tag, t)) {
                        found_tag = true;
                        break;
                    }
                }
                if (!found_tag) continue;
            }

            if (filter_status) |s| {
                const status = node.metadata.get("status") orelse "";
                if (!std.mem.eql(u8, status, s)) continue;
            }

            const ctx = try kb_graph.getContext(entry.key_ptr.*);
            defer allocator.free(ctx);

            const rank = pr_scores.get(node.title) orelse 0.0;
            try bundle.writer.print("**PageRank:** {d:.4}\n", .{rank});
            try bundle.writer.print("---\n{s}\n", .{ctx});
        }

        const bundle_data = try bundle.toOwnedSlice();
        defer allocator.free(bundle_data);
        const bundle_path = try std.fs.path.join(allocator, &[_][]const u8{ kb_dir_path, "llm_knowledge.md" });
        defer allocator.free(bundle_path);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = bundle_path, .data = bundle_data });
        std.debug.print("Knowledge bundle written to {s}\n", .{bundle_path});
    } else if (std.mem.eql(u8, mode, "path")) {
        if (args.len < 5) {
            std.debug.print(
                \\Usage: {s} path <kb_dir> <start_node> <end_node>
                \\
            , .{args[0]});
            return;
        }
        const start = args[3];
        const end = args[4];

        if (try kb_graph.findShortestPath(start, end)) |path| {
            defer allocator.free(path);
            std.debug.print("Shortest path from '{s}' to '{s}':\n", .{ start, end });
            for (path, 0..) |step, i| {
                std.debug.print("{s}{s}", .{ step, if (i == path.len - 1) "" else " -> " });
                allocator.free(step);
            }
            std.debug.print("\n", .{});
        } else {
            std.debug.print("No path found between '{s}' and '{s}'.\n", .{ start, end });
        }
    } else if (std.mem.eql(u8, mode, "clusters")) {
        const csv = try kb_graph.generateMapCsv();
        defer allocator.free(csv);

        const csv_path = try std.fs.path.join(allocator, &[_][]const u8{ kb_dir_path, "graph.csv" });
        defer allocator.free(csv_path);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = csv_path, .data = csv });
        std.debug.print("Knowledge graph map written to {s}\n", .{csv_path});
    } else if (std.mem.eql(u8, mode, "gc")) {
        var threshold: usize = 3;
        var arg_j: usize = 3;
        while (arg_j < args.len) : (arg_j += 1) {
            if (std.mem.eql(u8, args[arg_j], "--threshold") and arg_j + 1 < args.len) {
                threshold = try std.fmt.parseInt(usize, args[arg_j + 1], 10);
                arg_j += 1;
            }
        }

        var report = try kb_graph.getGcReport(threshold);
        defer report.deinit(allocator);

        std.debug.print("# Knowledge Garbage Collection Report\n\n", .{});

        std.debug.print("## Orphan Notes ({d})\n", .{report.orphans.items.len});
        if (report.orphans.items.len == 0) {
            std.debug.print("No orphan notes found.\n", .{});
        } else {
            for (report.orphans.items) |node| {
                std.debug.print("- [[{s}]] ({s})\n", .{ node.title, node.path });
            }
        }

        std.debug.print("\n## Island Nodes (Small Detached Cliques, size <= {d})\n", .{threshold});
        if (report.islands.items.len == 0) {
            std.debug.print("No island nodes found.\n", .{});
        } else {
            for (report.islands.items, 0..) |cluster, i| {
                std.debug.print("Island {d} (Size: {d}):\n", .{ i + 1, cluster.nodes.items.len });
                for (cluster.nodes.items) |node| {
                    std.debug.print("  - [[{s}]] ({s})\n", .{ node.title, node.path });
                }
            }
        }
    } else if (std.mem.eql(u8, mode, "similar")) {
        if (args.len < 4) {
            std.debug.print(
                \\Usage: {s} similar <kb_dir> <node_title>
                \\
            , .{args[0]});
            return;
        }
        const target = args[3];
        const similarities = try kb_graph.findSimilarNodes(target, 5);
        defer allocator.free(similarities);

        if (similarities.len == 0) {
            std.debug.print("No similar nodes found for '{s}'.\n", .{target});
        } else {
            std.debug.print("Nodes similar to '{s}':\n", .{target});
            for (similarities) |sim| {
                std.debug.print("- {s} (Score: {d:.4})\n", .{ sim.node.title, sim.score });
            }
        }
    } else if (std.mem.eql(u8, mode, "suggest")) {
        // Link suggestion: find content-similar but unlinked node pairs
        var suggest_threshold: f32 = 0.1;
        var arg_j: usize = 3;
        while (arg_j < args.len) : (arg_j += 1) {
            if (std.mem.eql(u8, args[arg_j], "--threshold") and arg_j + 1 < args.len) {
                suggest_threshold = try std.fmt.parseFloat(f32, args[arg_j + 1]);
                arg_j += 1;
            }
        }

        const suggestions = try kb_graph.suggestLinks(suggest_threshold, 10);
        defer allocator.free(suggestions);

        if (suggestions.len == 0) {
            std.debug.print("No link suggestions found (threshold: {d:.2}).\n", .{suggest_threshold});
        } else {
            std.debug.print("# Suggested Links (threshold >= {d:.2})\n\n", .{suggest_threshold});
            for (suggestions) |s| {
                std.debug.print("- [[{s}]] <-> [[{s}]] (Similarity: {d:.4})\n", .{ s.source.title, s.target.title, s.score });
            }
        }
    } else if (std.mem.eql(u8, mode, "visualize")) {
        const json_data = try kb_graph.exportGraphJson(kb_dir_path);
        defer allocator.free(json_data);

        const graph_path = try std.fs.path.join(allocator, &[_][]const u8{ kb_dir_path, "graph.json" });
        defer allocator.free(graph_path);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = graph_path, .data = json_data });
        std.debug.print("Graph data written to {s}. Use a web server to view the dashboard.\n", .{graph_path});
    } else {
        var iter = kb_graph.nodes.iterator();
        while (iter.next()) |entry| {
            const node = entry.value_ptr;

            // Check filters
            if (filter_tag) |t| {
                var found_tag = false;
                for (node.tags.items) |tag| {
                    if (std.mem.eql(u8, tag, t)) {
                        found_tag = true;
                        break;
                    }
                }
                if (!found_tag) continue;
            }

            if (filter_status) |s| {
                const status = node.metadata.get("status") orelse "";
                if (!std.mem.eql(u8, status, s)) continue;
            }

            const ctx = try kb_graph.getContext(entry.key_ptr.*);
            defer allocator.free(ctx);
            const rank = pr_scores.get(node.title) orelse 0.0;
            std.debug.print("\n--- Knowledge Item (Rank: {d:.4}) ---\n{s}\n", .{ rank, ctx });
        }
    }
}

fn calculateHash(io: std.Io, path: []const u8) ![32]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var read_buf: [8192]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);

    var buffer: [4096]u8 = undefined;
    while (true) {
        const bytes_read = try file_reader.interface.readSliceShort(&buffer);
        if (bytes_read == 0) break;
        hash.update(buffer[0..bytes_read]);
    }
    return hash.finalResult();
}

fn calculateHashFromReader(reader: anytype) ![32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [8192]u8 = undefined;
    var r = reader;
    while (true) {
        const bytes_read = try r.readSliceShort(&buffer);
        if (bytes_read == 0) break;
        hash.update(buffer[0..bytes_read]);
    }
    return hash.finalResult();
}

test {
    std.testing.refAllDecls(@This());
}

test "calculateHashFromReader: consistent hashing" {
    const content = "hello world";
    const reader1 = std.Io.Reader.fixed(content);

    const hash1 = try calculateHashFromReader(reader1);

    const reader2 = std.Io.Reader.fixed(content);
    const hash2 = try calculateHashFromReader(reader2);

    try std.testing.expectEqualSlices(u8, &hash1, &hash2);

    // Known SHA256 for "hello world"
    const expected_hex = "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9";
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, expected_hex);
    try std.testing.expectEqualSlices(u8, &expected, &hash1);
}
