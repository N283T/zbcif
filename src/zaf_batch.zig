const std = @import("std");
const bcif_reader = @import("zbiokit_bcif").decode_mod;
const compression = @import("compression.zig");
const mmcif = @import("mmcif.zig");
const zaf = @import("zaf.zig");
const zaf_collection = @import("zaf_collection.zig");

const Io = std.Io;

/// Default per-file limit for both stored and decompressed input data.
pub const default_max_input_bytes: usize = 1024 * 1024 * 1024;

pub const Options = struct {
    /// Number of file-level workers. Zero selects the logical CPU count.
    jobs: usize = 0,
    max_input_bytes: usize = default_max_input_bytes,
    /// Maximum aggregate standalone ZAF bytes admitted to collection packing.
    max_total_zaf_bytes: usize = default_max_input_bytes,
    templates: bool = true,
    /// Verify every reconstructed standalone ZAF before returning a collection.
    verify_full: bool = true,
};

/// Per-input outcome. Items remain in exactly the same order as the input path
/// slice, irrespective of worker completion order or collection record order.
/// `path` borrows from the input slice passed to `encodeArchiveShard`.
pub const ItemResult = struct {
    path: []const u8,
    record_id: ?[]u8 = null,
    failure: ?anyerror = null,
    input_bytes: usize = 0,
    zaf_bytes: usize = 0,

    pub fn succeeded(self: ItemResult) bool {
        return self.failure == null;
    }
};

pub const Result = struct {
    allocator: std.mem.Allocator,
    items: []ItemResult,
    collection: ?[]u8 = null,
    input_bytes: usize = 0,
    zaf_bytes: usize = 0,
    failure_count: usize = 0,

    pub fn deinit(self: *Result) void {
        for (self.items) |item| {
            if (item.record_id) |id| self.allocator.free(id);
        }
        self.allocator.free(self.items);
        if (self.collection) |bytes| self.allocator.free(bytes);
        self.* = undefined;
    }

    pub fn succeeded(self: Result) bool {
        return self.failure_count == 0 and self.collection != null;
    }

    pub fn verifyFull(self: Result, allocator: std.mem.Allocator) !void {
        const bytes = self.collection orelse return error.ShardHasFailures;
        var view = try zaf_collection.open(allocator, bytes);
        defer view.deinit();
        try zaf_collection.verifyFull(allocator, view);
    }
};

const Slot = struct {
    encoded: ?[]u8 = null,
    failure: ?anyerror = null,
    input_bytes: usize = 0,
};

const WorkerContext = struct {
    io: Io,
    paths: []const []const u8,
    slots: []Slot,
    max_input_bytes: usize,
    max_total_zaf_bytes: usize,
    budget_mutex: Io.Mutex = .init,
    retained_zaf_bytes: usize = 0,
    next_index: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
};

/// Encode one collection shard in-process using file-level parallelism.
///
/// All inputs use the lossless `archive` preset. If any input fails, every
/// input is still attempted and a result with `collection == null` is returned
/// so callers can persist the complete failure set. Shard-level failures such
/// as duplicate record IDs are returned as errors.
pub fn encodeArchiveShard(
    allocator: std.mem.Allocator,
    io: Io,
    paths: []const []const u8,
    options: Options,
) !Result {
    if (paths.len == 0) return error.EmptyShard;
    if (options.max_input_bytes == 0 or options.max_total_zaf_bytes == 0)
        return error.InvalidInputLimit;

    const slots = try allocator.alloc(Slot, paths.len);
    defer allocator.free(slots);
    @memset(slots, .{});
    defer {
        for (slots) |slot| {
            if (slot.encoded) |bytes| std.heap.smp_allocator.free(bytes);
        }
    }

    const requested_jobs = if (options.jobs == 0)
        std.Thread.getCpuCount() catch 1
    else
        options.jobs;
    const actual_jobs = @min(@max(requested_jobs, 1), paths.len);
    var context = WorkerContext{
        .io = io,
        .paths = paths,
        .slots = slots,
        .max_input_bytes = options.max_input_bytes,
        .max_total_zaf_bytes = options.max_total_zaf_bytes,
    };

    const threads = try allocator.alloc(std.Thread, actual_jobs);
    defer allocator.free(threads);
    var spawned: usize = 0;
    errdefer joinThreads(threads, spawned);
    for (threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, worker, .{&context});
        spawned += 1;
    }
    joinThreads(threads, spawned);

    var result = Result{
        .allocator = allocator,
        .items = try allocator.alloc(ItemResult, paths.len),
    };
    for (paths, result.items) |path, *item| item.* = .{ .path = path };
    errdefer result.deinit();

    for (paths, slots, result.items) |path, slot, *item| {
        item.* = .{
            .path = path,
            .failure = slot.failure,
            .input_bytes = slot.input_bytes,
            .zaf_bytes = if (slot.encoded) |bytes| bytes.len else 0,
        };
        result.input_bytes = std.math.add(usize, result.input_bytes, slot.input_bytes) catch
            return error.ShardSizeOverflow;
        if (slot.failure) |_| {
            result.failure_count += 1;
            continue;
        }
        const encoded = slot.encoded orelse return error.MissingWorkerResult;
        result.zaf_bytes = std.math.add(usize, result.zaf_bytes, encoded.len) catch
            return error.ShardSizeOverflow;
        const layout = try zaf.scanLayout(encoded);
        item.record_id = try allocator.dupe(u8, layout.block_name);
    }

    if (result.failure_count != 0) return result;
    if (result.zaf_bytes > options.max_total_zaf_bytes) return error.ShardInputsTooLarge;

    const inputs = try allocator.alloc(zaf_collection.Input, paths.len);
    defer allocator.free(inputs);
    for (slots, inputs) |slot, *input| input.* = .{ .bytes = slot.encoded.? };
    result.collection = try zaf_collection.pack(allocator, inputs, .{
        .templates = options.templates,
    });
    if (options.verify_full) try result.verifyFull(allocator);
    return result;
}

fn joinThreads(threads: []std.Thread, spawned: usize) void {
    for (threads[0..@min(threads.len, spawned)]) |thread| thread.join();
}

fn worker(context: *WorkerContext) void {
    // Reusing one arena per worker avoids allocator and mmap churn while still
    // bounding live parse/encode state to the largest file seen by that worker.
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();

    while (true) {
        const index = context.next_index.fetchAdd(1, .monotonic);
        if (index >= context.paths.len) return;

        var input_bytes: usize = 0;
        const temporary = encodeOneArchive(
            arena.allocator(),
            context.io,
            context.paths[index],
            context.max_input_bytes,
            &input_bytes,
        ) catch |err| {
            context.slots[index] = .{ .failure = err, .input_bytes = input_bytes };
            _ = arena.reset(.retain_capacity);
            continue;
        };
        context.budget_mutex.lockUncancelable(context.io);
        const over_budget = temporary.len > context.max_total_zaf_bytes -| context.retained_zaf_bytes;
        if (!over_budget) context.retained_zaf_bytes += temporary.len;
        context.budget_mutex.unlock(context.io);
        if (over_budget) {
            context.slots[index] = .{ .failure = error.ShardInputsTooLarge, .input_bytes = input_bytes };
            _ = arena.reset(.retain_capacity);
            continue;
        }
        const durable = std.heap.smp_allocator.dupe(u8, temporary) catch |err| {
            context.budget_mutex.lockUncancelable(context.io);
            context.retained_zaf_bytes -= temporary.len;
            context.budget_mutex.unlock(context.io);
            context.slots[index] = .{ .failure = err, .input_bytes = input_bytes };
            _ = arena.reset(.retain_capacity);
            continue;
        };
        context.slots[index] = .{ .encoded = durable, .input_bytes = input_bytes };
        _ = arena.reset(.retain_capacity);
    }
}

fn encodeOneArchive(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    max_input_bytes: usize,
    input_bytes: *usize,
) ![]u8 {
    const stored = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_input_bytes));
    input_bytes.* = stored.len;
    const uncompressed_path = stripCompressionSuffix(path);
    const source = if (std.mem.endsWith(u8, path, ".gz"))
        try compression.gunzipAllocLimit(allocator, stored, max_input_bytes)
    else if (std.mem.endsWith(u8, path, ".zst"))
        try compression.unzstdAllocLimit(allocator, stored, max_input_bytes)
    else
        stored;

    var document = if (std.mem.endsWith(u8, uncompressed_path, ".bcif"))
        try bcif_reader.parse(allocator, source)
    else if (std.mem.endsWith(u8, uncompressed_path, ".cif") or
        std.mem.endsWith(u8, uncompressed_path, ".mmcif"))
        try mmcif.parse(allocator, source)
    else
        return error.UnsupportedInputExtension;
    defer document.deinit();
    return zaf.encodeWithOptions(allocator, document, .defaults(.archive));
}

fn stripCompressionSuffix(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".gz")) return path[0 .. path.len - 3];
    if (std.mem.endsWith(u8, path, ".zst")) return path[0 .. path.len - 4];
    return path;
}

fn fixtureWithBlock(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const fixture = @embedFile("fixtures/af2-profile.cif");
    const newline = std.mem.indexOfScalar(u8, fixture, '\n').?;
    return std.mem.concat(allocator, u8, &.{ "data_", name, fixture[newline..] });
}

test "parallel archive shard is deterministic and preserves input result order" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const names = [_][]const u8{ "batch-c", "batch-a", "batch-b" };
    var paths: [names.len][:0]u8 = undefined;
    var path_views: [names.len][]const u8 = undefined;
    var initialized: usize = 0;
    defer for (paths[0..initialized]) |path| allocator.free(path);
    for (names, 0..) |name, index| {
        const text = try fixtureWithBlock(allocator, name);
        defer allocator.free(text);
        const filename = try std.fmt.allocPrint(allocator, "{s}.cif", .{name});
        defer allocator.free(filename);
        try temporary.dir.writeFile(io, .{ .sub_path = filename, .data = text });
        paths[index] = try temporary.dir.realPathFileAlloc(io, filename, allocator);
        path_views[index] = paths[index];
        initialized += 1;
    }

    var sequential = try encodeArchiveShard(allocator, io, &path_views, .{ .jobs = 1 });
    defer sequential.deinit();
    var parallel = try encodeArchiveShard(allocator, io, &path_views, .{ .jobs = 3 });
    defer parallel.deinit();

    try std.testing.expect(sequential.succeeded());
    try std.testing.expect(parallel.succeeded());
    try std.testing.expectEqualSlices(u8, sequential.collection.?, parallel.collection.?);
    for (names, parallel.items) |name, item| {
        try std.testing.expect(item.succeeded());
        try std.testing.expectEqualStrings(name, item.record_id.?);
    }
    try parallel.verifyFull(allocator);

    var view = try zaf_collection.open(allocator, parallel.collection.?);
    defer view.deinit();
    try std.testing.expectEqual(@as(usize, 3), view.records.len);
    try std.testing.expectEqualStrings("batch-a", view.records[0].id);
    for (view.records) |record| try std.testing.expectEqual(zaf.Preset.archive, record.wire_preset);
}

test "archive shard attempts every input and withholds collection on failure" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const first = try fixtureWithBlock(allocator, "failure-a");
    defer allocator.free(first);
    const third = try fixtureWithBlock(allocator, "failure-c");
    defer allocator.free(third);
    try temporary.dir.writeFile(io, .{ .sub_path = "a.cif", .data = first });
    try temporary.dir.writeFile(io, .{ .sub_path = "bad.cif", .data = "not a CIF" });
    try temporary.dir.writeFile(io, .{ .sub_path = "c.cif", .data = third });

    var paths: [3][:0]u8 = undefined;
    var path_views: [3][]const u8 = undefined;
    var initialized: usize = 0;
    defer for (paths[0..initialized]) |path| allocator.free(path);
    inline for (.{ "a.cif", "bad.cif", "c.cif" }, 0..) |name, index| {
        paths[index] = try temporary.dir.realPathFileAlloc(io, name, allocator);
        path_views[index] = paths[index];
        initialized += 1;
    }

    var result = try encodeArchiveShard(allocator, io, &path_views, .{ .jobs = 3 });
    defer result.deinit();
    try std.testing.expect(!result.succeeded());
    try std.testing.expect(result.collection == null);
    try std.testing.expectEqual(@as(usize, 1), result.failure_count);
    try std.testing.expectEqualStrings("failure-a", result.items[0].record_id.?);
    try std.testing.expect(result.items[1].failure != null);
    try std.testing.expectEqualStrings("failure-c", result.items[2].record_id.?);
    try std.testing.expectError(error.ShardHasFailures, result.verifyFull(allocator));
}

test "archive shard rejects empty input" {
    try std.testing.expectError(
        error.EmptyShard,
        encodeArchiveShard(std.testing.allocator, std.testing.io, &.{}, .{}),
    );
}

test "archive shard enforces its aggregate retained ZAF budget" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const text = try fixtureWithBlock(allocator, "budget-limit");
    defer allocator.free(text);
    try temporary.dir.writeFile(io, .{ .sub_path = "budget.cif", .data = text });
    const path = try temporary.dir.realPathFileAlloc(io, "budget.cif", allocator);
    defer allocator.free(path);

    var result = try encodeArchiveShard(allocator, io, &.{path}, .{
        .jobs = 1,
        .max_total_zaf_bytes = 1,
    });
    defer result.deinit();
    try std.testing.expect(!result.succeeded());
    try std.testing.expectEqual(@as(usize, 1), result.failure_count);
    try std.testing.expectEqual(error.ShardInputsTooLarge, result.items[0].failure.?);
    try std.testing.expect(result.collection == null);
}
