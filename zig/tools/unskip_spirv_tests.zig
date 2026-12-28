const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Dir = Io.Dir;
const Ast = std.zig.Ast;

const usage =
    \\Usage: unskip_spirv_tests <zig> <spirv-test-executor> <test-file-or-directory>
    \\
    \\For example:
    \\ZIG_LIB_DIR=$PWD/lib ZVTX_PLATFORM=radv \
    \\    zig-out/bin/zig run tools/unskip_spirv_tests.zig -- zig-out/bin/zig \
    \\    ../zig-spirv-test-executor/zig-out/bin/zig-spirv-test-executor test/behavior
    \\
    \\Runs behavior tests with an SPIR-V skip on spirv64-vulkan and removes
    \\the guard if the test passes.
    \\
;
const build_source =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    const source = b.option([]const u8, "source", "Test source").?;
    \\    const executor = b.option([]const u8, "executor", "SPIR-V test executor").?;
    \\    const tests = b.addTest(.{
    \\        .root_module = b.createModule(.{
    \\            .root_source_file = .{ .cwd_relative = source },
    \\            .target = b.resolveTargetQuery(std.Target.Query.parse(.{
    \\                .arch_os_abi = "spirv64-vulkan",
    \\                .cpu_features = "vulkan_v1_2+variable_pointers+float16+float64+int8+int16+int64",
    \\            }) catch unreachable),
    \\        }),
    \\    });
    \\    const run = b.addRunFile(.{ .cwd_relative = executor });
    \\    run.addFileArg2(tests.getEmittedBin(), .{});
    \\    run.setEnvironmentVariable("MESA_VK_IGNORE_CONFORMANCE_WARNING", "1");
    \\    run.enableProtocolMode(.{});
    \\    const step = b.step("run", "Run Test");
    \\    step.dependOn(&run.step);
    \\    b.setDefaultStep(step);
    \\}
    \\
;

const Test = struct {
    decl: Ast.Node.Index,
    name: []const u8,
    skip: Ast.Node.Index,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.skip();
    const zig = args.next() orelse std.process.fatal(usage, .{});
    const executor_arg = args.next() orelse std.process.fatal(usage, .{});
    const test_path = args.next() orelse std.process.fatal(usage, .{});
    if (args.skip()) std.process.fatal(usage, .{});
    const executor = try Dir.realPathFileAlloc(.cwd(), io, executor_arg, arena);
    const executor_option = try arena.print("-Dexecutor={s}", .{executor});

    var files: std.ArrayList([]const u8) = .empty;
    switch ((try Dir.statFile(.cwd(), io, test_path, .{})).kind) {
        .file => try files.append(arena, test_path),
        .directory => {
            var dir = try Dir.openDir(.cwd(), io, test_path, .{ .iterate = true });
            defer dir.close(io);
            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                if (entry.kind != .file or !mem.endsWith(u8, entry.name, ".zig")) continue;
                const path = try std.fs.path.join(arena, &.{ test_path, entry.name });
                try files.append(arena, path);
            }
        },
        else => std.process.fatal("{s}: expected a regular file or directory", .{test_path}),
    }

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;
    const progress = std.Progress.start(io, .{ .estimated_total_items = files.items.len });
    const cache_dir = init.environ_map.get("ZIG_LOCAL_CACHE_DIR") orelse ".zig-cache";
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const run_id = std.fmt.bytesToHex(random_bytes, .lower);
    const temp_name = try arena.print("unskip-{s}", .{run_id});
    const build_dir = try std.fs.path.join(arena, &.{ cache_dir, temp_name });
    try Dir.createDirPath(.cwd(), io, cache_dir);
    try Dir.createDir(.cwd(), io, build_dir, .default_dir);
    defer Dir.deleteTree(.cwd(), io, build_dir) catch {};
    const build_path = try std.fs.path.join(arena, &.{ build_dir, "build.zig" });
    try Dir.writeFile(.cwd(), io, .{ .sub_path = build_path, .data = build_source });

    var total_removed: usize = 0;
    var files_changed: usize = 0;
    for (files.items) |path| {
        var file_arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer file_arena.deinit();
        const aa = file_arena.allocator();
        const basename = std.fs.path.basename(path);
        const source = try Dir.readFileAlloc(.cwd(), io, path, aa, .unlimited);
        if (mem.find(u8, source, "isSpirv()") == null) {
            progress.completeOne();
            continue;
        }

        const ast: Ast = try .parse(aa, try aa.dupeSentinel(u8, source, 0), .{});
        if (ast.errors.len != 0) std.process.fatal("{s}: parse error", .{path});

        var tests: std.ArrayList(Test) = .empty;
        for (ast.rootDecls()) |decl| {
            if (ast.nodeTag(decl) != .test_decl) continue;
            const name_token, const body = ast.nodeData(decl).opt_token_and_node;
            const skip = findSkip(ast, body) orelse continue;
            const name = if (name_token.unwrap()) |token| name: {
                const text = ast.tokenSlice(token);
                if (ast.tokenTag(token) == .string_literal) {
                    break :name try std.zig.string_literal.parseAlloc(aa, text);
                }
                break :name text;
            } else try aa.print(
                "test at line {d}",
                .{ast.tokenLocation(0, ast.firstToken(decl)).line + 1},
            );
            try tests.append(aa, .{ .decl = decl, .name = name, .skip = skip });
        }
        if (tests.items.len == 0) {
            progress.completeOne();
            continue;
        }

        const file_node = progress.start(basename, tests.items.len);
        defer file_node.end();
        const variant_name = try aa.print(".{s}.zig", .{temp_name});
        const variant_path = try std.fs.path.join(aa, &.{ std.fs.path.dirname(path) orelse ".", variant_name });
        const variant_file = try Dir.createFile(.cwd(), io, variant_path, .{ .exclusive = true });
        variant_file.close(io);
        defer Dir.deleteFile(.cwd(), io, variant_path) catch {};
        const variant_absolute = try Dir.realPathFileAlloc(.cwd(), io, variant_path, aa);
        const source_option = try aa.print("-Dsource={s}", .{variant_absolute});

        var removed: Ast.Render.Fixups = .{};
        for (tests.items) |candidate| {
            var test_arena = std.heap.ArenaAllocator.init(init.gpa);
            defer test_arena.deinit();
            const test_gpa = test_arena.allocator();
            const test_node = file_node.start(candidate.name, 0);
            defer test_node.end();

            var fixups: Ast.Render.Fixups = .{};
            try fixups.omit_nodes.put(test_gpa, candidate.skip, {});
            for (ast.rootDecls()) |decl| {
                if (decl == candidate.decl or ast.nodeTag(decl) != .test_decl) continue;
                try fixups.omit_nodes.put(test_gpa, decl, {});
            }

            var variant: Io.Writer.Allocating = .init(test_gpa);
            try ast.render(test_gpa, &variant.writer, fixups);
            try Dir.writeFile(.cwd(), io, .{ .sub_path = variant_path, .data = variant.written() });

            const result = std.process.run(test_gpa, io, .{
                .argv = &.{
                    zig,           "build",         "--build-file", build_path,
                    "--summary",   "all",           "--color",      "off",
                    source_option, executor_option,
                },
                .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
                .progress_node = test_node,
            }) catch |err| switch (err) {
                error.Timeout => continue,
                else => |e| return e,
            };
            if (!result.term.eql(.success)) continue;
            if (mem.find(u8, result.stderr, "; 1/1 tests passed\n") == null) continue;

            try removed.omit_nodes.put(aa, candidate.skip, {});
            std.debug.print("{s}: removed skip for {s}\n", .{ basename, candidate.name });
        }

        std.debug.print("{s}: {d}/{d} skips removed\n", .{ basename, removed.omit_nodes.count(), tests.items.len });
        if (removed.omit_nodes.count() == 0) continue;

        var final: Io.Writer.Allocating = .init(aa);
        try ast.render(aa, &final.writer, removed);
        try Dir.writeFile(.cwd(), io, .{ .sub_path = path, .data = final.written() });
        total_removed += removed.omit_nodes.count();
        files_changed += 1;
    }

    progress.end();
    try stdout.print("\nDONE: removed {d} skips across {d} files\n", .{ total_removed, files_changed });
    try stdout.flush();
}

fn findSkip(ast: Ast, body: Ast.Node.Index) ?Ast.Node.Index {
    var buf: [2]Ast.Node.Index = undefined;
    for (ast.blockStatements(&buf, body) orelse return null) |statement| {
        const if_full = ast.fullIf(statement) orelse continue;
        if (if_full.ast.else_expr.unwrap() != null) continue;

        var args_buf: [1]Ast.Node.Index = undefined;
        const call = ast.fullCall(&args_buf, if_full.ast.cond_expr) orelse continue;
        if (call.ast.params.len != 0) continue;
        if (!mem.eql(u8, ast.getNodeSource(call.ast.fn_expr), "builtin.cpu.arch.isSpirv")) continue;

        var return_node = if_full.ast.then_expr;
        var then_buf: [2]Ast.Node.Index = undefined;
        if (ast.blockStatements(&then_buf, return_node)) |statements| {
            if (statements.len != 1) continue;
            return_node = statements[0];
        }
        if (ast.nodeTag(return_node) != .@"return") continue;
        const value = ast.nodeData(return_node).opt_node.unwrap() orelse continue;
        if (mem.eql(u8, ast.getNodeSource(value), "error.SkipZigTest")) return statement;
    }
    return null;
}
