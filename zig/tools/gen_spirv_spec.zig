const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.safety.assert;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;
const trim = std.mem.trim;
const g = @import("spirv/grammar.zig");
const CoreRegistry = g.CoreRegistry;
const ExtensionRegistry = g.ExtensionRegistry;
const Instruction = g.Instruction;
const OperandKind = g.OperandKind;
const Enumerant = g.Enumerant;
const Operand = g.Operand;
const OperandKindMap = std.array_hash_map.String(OperandKind);
const ExtendedOperandKindSet = std.StringHashMapUnmanaged(void);

const allowed_vendors = [_][]const u8{ "KHR", "EXT" };
const set_names = std.StaticStringMap(struct { []const u8, []const u8 }).initComptime(.{
    .{ "opencl.std.100", .{ "OpenCL.std", "OpenClOpcode" } },
    .{ "glsl.std.450", .{ "GLSL.std.450", "GlslOpcode" } },
    .{ "nonsemantic.shader.debuginfo.100", .{ "NonSemantic.Shader.DebugInfo.100", "ShaderDebugInfoOpCode" } },
});
const usage_message =
    \\Usage: {s} <SPIRV-Headers path> <SPIRV-Registry path>
    \\
    \\Generates Zig bindings for SPIR-V specifications found in the SPIRV-Headers
    \\and SPIRV-Registry repositories. The result, printed to stdout, should be
    \\used to update src/codegen/spirv/spec.zig.
    \\
    \\<SPIRV-Headers path> should point to a clone of https://github.com/KhronosGroup/SPIRV-Headers
    \\<SPIRV-Registry path> should point to a clone of https://github.com/KhronosGroup/SPIRV-Headers
    \\
;

const Extension = struct {
    name: []const u8,
    opcode_name: []const u8,
    spec: ExtensionRegistry,
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        const stderr = std.debug.lockStderr(&.{});
        const w = &stderr.file_writer.interface;
        w.print(usage_message, .{args[0]}) catch std.process.exit(1);
        return 1;
    }

    const json_path = try Io.Dir.path.join(arena, &.{ args[1], "include/spirv/unified1/" });
    const headers_dir = try Io.Dir.cwd().openDir(io, json_path, .{ .iterate = true });
    defer headers_dir.close(io);
    const registry_dir = try Io.Dir.cwd().openDir(io, args[2], .{});
    defer registry_dir.close(io);

    var core_spec = try readRegistry(io, arena, CoreRegistry, headers_dir, "spirv.core.grammar.json");
    std.mem.sortUnstable(Instruction, core_spec.instructions, {}, Instruction.lessThan);
    keepEnabled(&core_spec.instructions, core_spec.operand_kinds);

    var exts: std.ArrayList(Extension) = .empty;
    var it = headers_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        try readExtRegistry(io, arena, &exts, headers_dir, entry.name);
    }

    var allocating: std.Io.Writer.Allocating = .init(arena);
    defer allocating.deinit();
    try render(arena, io, registry_dir, &allocating.writer, core_spec, exts.items);
    const output = try allocating.toOwnedSliceSentinel(0);

    var tree: std.zig.Ast = try .parse(arena, output, .{});
    if (tree.errors.len != 0) {
        try std.zig.printAstErrorsToStderr(arena, io, tree, "", .auto);
        return 1;
    }

    var zir = try std.zig.AstGen.generate(arena, tree);
    if (zir.hasCompileErrors()) {
        var wip_errors: std.zig.ErrorBundle.Wip = try .init(arena);
        defer wip_errors.deinit();
        try wip_errors.addZirErrorMessages(zir, tree, output, "");
        var error_bundle = try wip_errors.toOwnedBundle("");
        defer error_bundle.deinit(arena);
        try error_bundle.renderToStderr(io, .{}, .auto);
    }

    const formatted_output = try tree.renderAlloc(arena);
    try Io.File.writeStreamingAll(.stdout(), io, formatted_output);

    return 0;
}

fn readExtRegistry(
    io: Io,
    arena: Allocator,
    exts: *std.ArrayList(Extension),
    dir: Io.Dir,
    sub_path: []const u8,
) !void {
    const filename = Io.Dir.path.basename(sub_path);
    if (!startsWith(u8, filename, "extinst.")) return;

    assert(std.mem.endsWith(u8, filename, ".grammar.json"));
    const name = filename["extinst.".len .. filename.len - ".grammar.json".len];
    const set_name = set_names.get(name) orelse {
        std.log.info("ignored instruction set '{s}'", .{name});
        return;
    };

    var spec = try readRegistry(io, arena, ExtensionRegistry, dir, sub_path);
    std.mem.sortUnstable(Instruction, spec.instructions, {}, Instruction.lessThan);
    keepEnabled(&spec.instructions, spec.operand_kinds);

    try exts.append(arena, .{
        .name = set_name.@"0",
        .opcode_name = set_name.@"1",
        .spec = spec,
    });
}

fn readRegistry(io: Io, arena: Allocator, comptime RegistryType: type, dir: Io.Dir, path: []const u8) !RegistryType {
    const spec = try dir.readFileAlloc(io, path, arena, .unlimited);
    var scanner: std.json.Scanner = .initCompleteInput(arena, spec);
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    const parsed = std.json.parseFromTokenSource(RegistryType, arena, &scanner, .{}) catch |err| {
        const stderr = std.debug.lockStderr(&.{});
        defer std.debug.unlockStderr();
        try diagnostics.dump(&stderr.file_writer.interface, err, path);
        return err;
    };
    return parsed.value;
}

fn render(
    arena: Allocator,
    io: Io,
    registry_dir: Io.Dir,
    writer: *std.Io.Writer,
    registry: CoreRegistry,
    extensions: []const Extension,
) !void {
    try writer.writeAll(
        \\//! This file is auto-generated by tools/gen_spirv_spec.zig.
        \\const std = @import("std");
        \\const assert = std.safety.assert;
        \\
        \\pub const Word = u32;
        \\pub const Version = bitpack struct(Word) {
        \\    padding: u8 = 0,
        \\    minor: u8,
        \\    major: u8,
        \\    padding0: u8 = 0,
        \\};
        \\pub const Generator = bitpack struct(Word) {
        \\    version: u16,
        \\    tool: u16,
        \\};
        \\pub const Header = extern struct {
        \\    magic: Word,
        \\    version: Version,
        \\    generator: Generator,
        \\    id_bound: Word,
        \\    schema: Word,
        \\};
        \\pub const InstructionHeader = bitpack struct(Word) {
        \\    opcode: Opcode,
        \\    word_count: u16,
        \\};
        \\pub const Id = enum(Word) {
        \\    none,
        \\    _,
        \\
        \\    pub fn format(id: Id, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        \\        switch (id) {
        \\            .none => try writer.writeAll("(none)"),
        \\            else => try writer.print("%{d}", .{@backingInt(id)}),
        \\        }
        \\    }
        \\};
        \\pub const IdRange = struct {
        \\    base: u32,
        \\    len: u32,
        \\
        \\    pub fn at(range: IdRange, i: usize) Id {
        \\        assert(i < range.len);
        \\        return @fromBackingInt(@intCast(range.base + i));
        \\    }
        \\};
        \\
        \\pub const LiteralInteger = Word;
        \\pub const LiteralString = []const u8;
        \\pub const LiteralContextDependentNumber = union(enum) {
        \\    int32: i32,
        \\    uint32: u32,
        \\    int64: i64,
        \\    uint64: u64,
        \\    float32: f32,
        \\    float64: f64,
        \\};
        \\pub const LiteralExtInstInteger = struct{ inst: Word };
        \\pub const LiteralSpecConstantOpInteger = struct { opcode: Opcode };
        \\pub const PairLiteralIntegerIdRef = struct { value: LiteralInteger, label: Id };
        \\pub const PairIdRefLiteralInteger = struct { target: Id, member: LiteralInteger };
        \\pub const PairIdRefIdRef = [2]Id;
        \\
        \\pub const Quantifier = enum {
        \\    required,
        \\    optional,
        \\    variadic,
        \\};
        \\
        \\pub const Operand = struct {
        \\    kind: OperandKind,
        \\    quantifier: Quantifier = .required,
        \\};
        \\
        \\pub const OperandCategory = enum {
        \\    bit_enum,
        \\    value_enum,
        \\    id,
        \\    literal,
        \\    composite,
        \\};
        \\
        \\pub const Enumerant = struct {
        \\    name: []const u8,
        \\    value: Word,
        \\    parameters: []const Operand,
        \\};
        \\
        \\pub const zig_generator_id: u16 = 41;
        \\
    );
    try writer.print("pub const magic_number: Word = {s};\n\n", .{registry.magic_number});

    var core_kinds: OperandKindMap = .empty;
    for (registry.operand_kinds) |kind| try core_kinds.putNoClobber(arena, kind.kind, kind);

    var all_kinds: std.ArrayList(OperandKind) = .empty;
    try all_kinds.appendSlice(arena, core_kinds.values());
    const extension_kinds = try arena.alloc(OperandKindMap, extensions.len);
    for (extensions, extension_kinds) |ext, *kind_map| {
        kind_map.* = .empty;
        for (ext.spec.operand_kinds) |kind| {
            var new_kind = kind;
            new_kind.kind = try std.mem.join(arena, ".", &.{ ext.name, kind.kind });
            try kind_map.putNoClobber(arena, kind.kind, new_kind);
        }
        try all_kinds.appendSlice(arena, kind_map.values());
    }

    const extended_operand_kinds = try extendedOperandKinds(arena, all_kinds.items);
    try renderClass(arena, writer, registry.instructions);
    try renderOperandKind(writer, all_kinds.items);
    try renderOpcodes(
        arena,
        writer,
        "Opcode",
        true,
        registry.instructions,
        extended_operand_kinds,
        core_kinds,
        .empty,
    );
    for (extensions, extension_kinds) |ext, kind_map| {
        try renderOpcodes(
            arena,
            writer,
            ext.opcode_name,
            false,
            ext.spec.instructions,
            extended_operand_kinds,
            core_kinds,
            kind_map,
        );
    }
    try renderOperandKinds(arena, writer, all_kinds.items, extended_operand_kinds);
    try renderInstructionSet(writer, extensions);
    try renderExtension(arena, io, registry_dir, writer, registry, all_kinds.items);
}

fn renderExtension(
    arena: Allocator,
    io: Io,
    registry_dir: Io.Dir,
    writer: *std.Io.Writer,
    registry: CoreRegistry,
    kinds: []const OperandKind,
) !void {
    try writer.writeAll("pub const Extension = enum {\n");
    for (0..registry.minor_version) |minor| {
        try writer.print("v{d}_{d},\n", .{ registry.major_version, minor + 1 });
    }

    var seen_extensions: std.array_hash_map.String([]const []const u8) = .empty;
    defer seen_extensions.deinit(arena);

    for ([_]?[]const u8{ "Capability", "StorageClass", null }) |kind_name| {
        for (kinds) |kind| {
            if (kind_name) |name| if (!eql(u8, name, kind.kind)) continue;
            for (kind.enumerants orelse continue) |e| {
                for (e.extensions) |ext| {
                    if (!isAllowedExtension(ext)) continue;
                    if (seen_extensions.contains(ext)) continue;
                    try seen_extensions.put(arena, ext, &.{});
                    try writer.print("{s},\n", .{ext});
                }
            }
        }
    }

    for (registry.instructions) |inst| for (inst.extensions) |ext| {
        if (!isAllowedExtension(ext)) continue;
        if (seen_extensions.contains(ext)) continue;
        try seen_extensions.put(arena, ext, &.{});
        try writer.print("{s},\n", .{ext});
    };

    var extension_index: usize = 0;
    while (extension_index < seen_extensions.count()) : (extension_index += 1) {
        const dependencies = try readExtensionDependencies(arena, io, registry_dir, seen_extensions.keys()[extension_index]);
        seen_extensions.values()[extension_index] = dependencies;
        for (dependencies) |dep| {
            if (!startsWith(u8, dep, "SPV_") or seen_extensions.contains(dep)) continue;
            try seen_extensions.put(arena, dep, &.{});
            try writer.print("{s},\n", .{dep});
        }
    }
    try writer.writeAll(
        \\
        \\pub fn dependencies(self: Extension) []const Extension {
        \\    return switch (self) {
        \\
    );

    for (seen_extensions.keys(), seen_extensions.values()) |extension, dependencies| {
        if (dependencies.len == 0) continue;
        try writer.print(".{s} => &.{{", .{extension});
        for (dependencies, 0..) |dep, i| {
            if (i != 0) try writer.writeAll(",");
            try writer.print(".{s}", .{dep});
        }
        try writer.writeAll("},\n");
    }
    try writer.writeAll("else => &.{},};}\n\n");

    try writer.writeAll(
        \\pub fn version(self: Extension) ?Version {
        \\    return switch (self) {
        \\
    );
    for (0..registry.minor_version) |index| {
        const major = registry.major_version;
        const minor = index + 1;
        try writer.print(".v{d}_{d} => .{{ .major = {d}, .minor = {d} }},\n", .{
            major,
            minor,
            major,
            minor,
        });
    }
    try writer.writeAll("else => null,};}\n");

    var core_versions: std.StringHashMapUnmanaged(u8) = .empty;
    for (kinds) |kind| {
        for (kind.enumerants orelse continue) |entry| {
            try recordExtensionVersion(arena, &core_versions, entry.extensions, entry.version);
        }
    }
    for (registry.instructions) |inst| {
        try recordExtensionVersion(arena, &core_versions, inst.extensions, inst.version);
    }

    try writer.writeAll(
        \\
        \\pub fn promotedIn(self: Extension) ?Extension {
        \\    return switch (self) {
        \\
    );
    for (seen_extensions.keys()) |extension| {
        const minor = core_versions.get(extension) orelse continue;
        if (minor == std.math.maxInt(u8)) continue;
        try writer.print(".{s} => .v1_{d},\n", .{ extension, minor });
    }
    try writer.writeAll("else => null,};}\n};\n");
}

fn readExtensionDependencies(
    arena: Allocator,
    io: Io,
    registry: Io.Dir,
    extension: []const u8,
) ![]const []const u8 {
    const vendor_end = std.mem.findScalarPos(u8, extension, "SPV_".len, '_').?;
    const path = try std.fmt.allocPrint(arena, "extensions/{s}/{s}.asciidoc", .{
        extension["SPV_".len..vendor_end], extension,
    });
    const text = try registry.readFileAlloc(io, path, arena, .unlimited);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (eql(u8, trim(u8, line, "= \t\r"), "Dependencies")) break;
    } else return &.{};

    var section: std.ArrayList(u8) = .empty;
    while (lines.next()) |line_untrimmed| {
        const line = trim(u8, line_untrimmed, " \t\r");
        if (eql(u8, line, "Overview")) break;
        if (startsWith(u8, line, "=") and std.mem.findScalar(u8, line, ' ') != null) break;
        if (line.len == 0) continue;
        if (section.items.len != 0) try section.append(arena, ' ');
        try section.appendSlice(arena, line);
    }

    var dependencies: std.ArrayList([]const u8) = .empty;
    var sentences = std.mem.splitSequence(u8, section.items, ". ");
    while (sentences.next()) |sentence| {
        const lower = try ascii.allocLowerString(arena, sentence);
        const markers = [_][]const u8{ "this extension requires ", "this extension depends on " };
        for (markers) |marker| {
            const start = std.mem.find(u8, lower, marker) orelse continue;
            const prefix = lower[0..start];
            if (startsWith(u8, prefix, "in modules")) {
                if (std.mem.find(u8, prefix, "shader") != null) break;
                std.log.err("unhandled requirement condition in {s}: {s}", .{ extension, sentence });
                return error.UnhandledExtensionDependency;
            }
            try parseExtensionDependencies(arena, extension, sentence[start + marker.len ..], &dependencies);
            break;
        }
    }
    return dependencies.items;
}

fn parseExtensionDependencies(
    arena: Allocator,
    extension: []const u8,
    text: []const u8,
    dependencies: *std.ArrayList([]const u8),
) !void {
    var first: ?[]const u8 = null;
    var previous: []const u8 = "";
    var previous_end: usize = 0;
    var core = false;
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        const provider = provider: {
            if (startsWith(u8, text[i..], "SPV_")) {
                i += "SPV_".len;
                while (i < text.len and (ascii.isAlphanumeric(text[i]) or text[i] == '_')) : (i += 1) {}
                break :provider text[start..i];
            }
            if (startsWith(u8, text[i..], "SPIR-V ")) {
                var version = text[i + "SPIR-V ".len ..];
                if (startsWith(u8, version, "version ")) version = version["version ".len..];
                if (version.len >= 3 and startsWith(u8, version, "1.") and ascii.isDigit(version[2])) {
                    i = text.len - version.len + 3;
                    break :provider try std.fmt.allocPrint(arena, "v1_{c}", .{version[2]});
                }
            }
            i += 1;
            continue;
        };

        const sep = text[previous_end..start];
        if (std.mem.find(u8, sep, " and ") != null) {
            if (first) |dep| if (!core) try dependencies.append(arena, dep);
            first = null;
            core = false;
        } else if (first != null and !eql(u8, previous, provider) and
            std.mem.find(u8, sep, " or ") == null and std.mem.findScalar(u8, sep, ',') == null)
        {
            std.log.err("unhandled requirement separator in {s}: {s}", .{ extension, text });
            return error.UnhandledExtensionDependency;
        }

        if (first == null) first = provider;
        core = core or eql(u8, provider, "v1_0");
        previous = provider;
        previous_end = i;
    }

    const dep = first orelse {
        std.log.err("unhandled requirement in {s}: {s}", .{ extension, text });
        return error.UnhandledExtensionDependency;
    };
    if (!core) try dependencies.append(arena, dep);
}

fn recordExtensionVersion(
    arena: Allocator,
    versions: *std.StringHashMapUnmanaged(u8),
    extensions: []const []const u8,
    version: ?[]const u8,
) !void {
    var minor: u8 = std.math.maxInt(u8);
    if (version) |v| {
        if (std.mem.cutPrefix(u8, v, "1.")) |minor_str| {
            const n = try std.fmt.parseInt(u8, minor_str, 10);
            if (n != 0) minor = n;
        }
    }
    for (extensions) |extension| {
        const entry = try versions.getOrPut(arena, extension);
        entry.value_ptr.* = if (entry.found_existing) @max(entry.value_ptr.*, minor) else minor;
    }
}

fn renderInstructionSet(writer: *std.Io.Writer, extensions: []const Extension) !void {
    try writer.writeAll(
        \\pub const InstructionSet = enum {
        \\    core,
    );
    for (extensions) |ext| try writer.print("{f},\n", .{fmtId(ext.name, false)});
    try writer.writeAll(
        \\
        \\pub fn operands(inst_set: InstructionSet, opcode: Word) ?[]const Operand {
        \\    return switch (inst_set) {
        \\        .core => if (std.enums.fromInt(Opcode, opcode)) |op| op.operands() else null,
        \\
    );
    for (extensions) |ext| try writer.print(
        ".{f} => if (std.enums.fromInt({f}, opcode)) |op| op.operands() else null,\n",
        .{ fmtId(ext.name, false), fmtId(ext.opcode_name, false) },
    );
    try writer.writeAll("};}};\n");
}

fn renderClass(arena: Allocator, writer: *std.Io.Writer, instructions: []const Instruction) !void {
    var class_map: std.array_hash_map.String(void) = .empty;
    for (instructions) |inst| {
        if (eql(u8, inst.class.?, "@exclude")) continue;
        try class_map.put(arena, inst.class.?, {});
    }
    try writer.writeAll("pub const Class = enum {\n");
    for (class_map.keys()) |class| try writer.print("{f},\n", .{fmtId(class, true)});
    try writer.writeAll("};\n\n");
}

const Formatter = struct {
    data: []const u8,
    snake_case: bool,

    fn format(f: Formatter, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (!f.snake_case) return writer.print("{f}", .{std.zig.fmtId(f.data)});
        var id_buf: [128]u8 = undefined;
        var fw: std.Io.Writer = .fixed(&id_buf);
        for (f.data, 0..) |c, i| switch (c) {
            '-', '_', '.', '~', ' ' => try fw.writeByte('_'),
            'a'...'z', '0'...'9' => try fw.writeByte(c),
            'A'...'Z' => {
                if ((i != 0 and ascii.isLower(f.data[i - 1])) or
                    (i != 0 and ascii.isUpper(f.data[i - 1]) and
                        i + 1 < f.data.len and ascii.isLower(f.data[i + 1])))
                {
                    try fw.writeAll(&.{ '_', ascii.toLower(c) });
                } else {
                    try fw.writeByte(ascii.toLower(c));
                }
            },
            else => unreachable,
        };
        try writer.print("{f}", .{std.zig.fmtId(fw.buffered())});
    }
};

fn fmtId(id: []const u8, snake_case: bool) std.fmt.Alt(Formatter, Formatter.format) {
    return .{ .data = .{ .data = id, .snake_case = snake_case } };
}

fn renderOperandKind(writer: *std.Io.Writer, operands: []const OperandKind) !void {
    try writer.writeAll(
        \\pub const OperandKind = enum {
        \\    opcode,
        \\
    );
    for (operands) |operand| try writer.print("{f},\n", .{fmtId(operand.kind, true)});
    try writer.writeAll(
        \\
        \\pub fn category(operand_kind: OperandKind) OperandCategory {
        \\    return switch (operand_kind) {
        \\        .opcode => .literal,
        \\
    );
    for (operands) |operand| try writer.print(".{f} => .{f},\n", .{
        fmtId(operand.kind, true),
        fmtId(@tagName(operand.category), true),
    });
    try writer.writeAll(
        \\    };
        \\}
        \\pub fn enumerants(operand_kind: OperandKind) []const Enumerant {
        \\    return switch (operand_kind) {
        \\        .opcode => unreachable,
        \\
    );
    for (operands) |operand| switch (operand.category) {
        .BitEnum, .ValueEnum => {
            try writer.print(".{f} => &.{{", .{fmtId(operand.kind, true)});
            for (operand.enumerants.?) |e| {
                if (e.value == .bitflag and eql(u8, e.enumerant, "None")) continue;
                try renderEnumerant(writer, e);
                try writer.writeAll(",");
            }
            try writer.writeAll("},\n");
        },
        else => try writer.print(".{f} => unreachable,\n", .{fmtId(operand.kind, true)}),
    };
    try writer.writeAll(
        \\    };
        \\}
        \\
        \\pub fn bases(operand_kind: OperandKind) []const OperandKind {
        \\    return switch (operand_kind) {
        \\
    );
    for (operands) |operand| {
        if (operand.category != .Composite) continue;
        try writer.print(".{f} => &.{{", .{fmtId(operand.kind, true)});
        for (operand.bases.?, 0..) |base, i| {
            if (i != 0) try writer.writeAll(", ");
            try writer.print(".{f}", .{fmtId(base, true)});
        }
        try writer.writeAll("},\n");
    }
    try writer.writeAll("else => unreachable,\n};\n}\n};\n");
}

fn renderEnumerant(writer: *std.Io.Writer, enumerant: Enumerant) !void {
    try writer.print(".{{.name = \"{s}\", .value = ", .{enumerant.enumerant});
    switch (enumerant.value) {
        .bitflag => |flag| try writer.writeAll(flag),
        .int => |int| try writer.print("{}", .{int}),
    }
    try writer.writeAll(", .parameters = &.{");
    for (enumerant.parameters, 0..) |param, i| {
        if (i != 0) try writer.writeAll(", ");
        try writer.print(".{{ .kind = .{f} }}", .{fmtId(param.kind, true)});
    }
    try writer.writeAll("}}");
}

fn renderOpcodes(
    arena: Allocator,
    writer: *std.Io.Writer,
    opcode_type_name: []const u8,
    want_operands: bool,
    instructions: []const Instruction,
    extended_operand_kinds: ExtendedOperandKindSet,
    core_kinds: OperandKindMap,
    local_kinds: OperandKindMap,
) !void {
    var inst_map: std.array_hash_map.Auto(u32, usize) = .empty;
    try inst_map.ensureTotalCapacity(arena, instructions.len);
    var aliases: std.ArrayList(struct { inst: usize, alias: usize }) = .empty;
    try aliases.ensureTotalCapacity(arena, instructions.len);

    for (instructions, 0..) |inst, i| {
        if (inst.class) |class| if (eql(u8, class, "@exclude")) continue;

        const result = inst_map.getOrPutAssumeCapacity(inst.opcode);
        if (!result.found_existing) {
            result.value_ptr.* = i;
            continue;
        }

        const existing = instructions[result.value_ptr.*];
        const tag_index = std.mem.findDiff(u8, inst.opname, existing.opname).?;
        const inst_priority = tagPriorityScore(inst.opname[tag_index..]);
        const existing_priority = tagPriorityScore(existing.opname[tag_index..]);
        if (inst_priority < existing_priority) {
            aliases.appendAssumeCapacity(.{ .inst = result.value_ptr.*, .alias = i });
            result.value_ptr.* = i;
        } else {
            aliases.appendAssumeCapacity(.{ .inst = i, .alias = result.value_ptr.* });
        }
    }

    const indices = inst_map.values();
    try writer.print("\npub const {f} = enum(u16) {{\n", .{fmtId(opcode_type_name, false)});
    for (indices) |i| {
        const inst = instructions[i];
        try writer.print("{f} = {},\n", .{ fmtId(inst.opname, false), inst.opcode });
    }
    try writer.writeAll("\n");

    for (aliases.items) |alias| try writer.print("pub const {f} = {f}.{f};\n", .{
        fmtId(instructions[alias.inst].opname, true),
        fmtId(opcode_type_name, false),
        fmtId(instructions[alias.alias].opname, true),
    });
    try writer.print(
        \\
        \\pub fn operands(opcode: {f}) []const Operand {{
        \\    return switch (opcode) {{
        \\
    , .{fmtId(opcode_type_name, false)});

    for (indices) |i| {
        const inst = instructions[i];
        try writer.print(".{f} => &.{{", .{fmtId(inst.opname, false)});
        for (inst.operands, 0..) |operand, j| {
            const kind = local_kinds.get(operand.kind) orelse core_kinds.get(operand.kind).?;
            if (j != 0) try writer.writeAll(", ");
            try writer.print(".{{ .kind = .{f}", .{fmtId(kind.kind, true)});
            if (operand.quantifier) |quantifier| {
                try writer.print(", .quantifier = .{s}", .{switch (quantifier) {
                    .@"?" => "optional",
                    .@"*" => "variadic",
                }});
            }
            try writer.writeAll(" }");
        }
        try writer.writeAll("},\n");
    }
    try writer.writeAll("};}\n");

    if (!want_operands) return writer.writeAll("};\n");

    try writer.writeAll(
        \\
        \\pub fn Operands(comptime opcode: Opcode) type {
        \\    return switch (opcode) {
        \\
    );
    for (indices) |i| {
        const inst = instructions[i];
        try renderOperand(writer, .instruction, inst.opname, inst.operands, extended_operand_kinds, false);
    }
    try writer.writeAll(
        \\    };
        \\}
        \\
        \\pub fn class(opcode: Opcode) Class {
        \\    return switch (@backingInt(opcode)) {
        \\
    );

    var first: usize = 0;
    while (first < indices.len) {
        const class = instructions[indices[first]].class.?;
        var last = first;
        while (last + 1 < indices.len and
            eql(u8, instructions[indices[last + 1]].class.?, class)) last += 1;

        while (last + 1 < indices.len) : (last += 1) {
            const last_class = instructions[indices[last + 1]].class.?;
            if (!eql(u8, last_class, class)) break;
        }

        const lo = instructions[indices[first]].opcode;
        const hi = instructions[indices[last]].opcode;
        if (lo == hi) {
            try writer.print("{d} => .{f},\n", .{ lo, fmtId(class, true) });
        } else {
            try writer.print("{d}...{d} => .{f},\n", .{ lo, hi, fmtId(class, true) });
        }
        first = last + 1;
    }

    try writer.writeAll(
        \\        else => unreachable,
        \\    };
        \\}
        \\
        \\pub fn resultIndex(opcode: Opcode) ?u8 {
        \\    const list = opcode.operands();
        \\    if (list.len == 0) return null;
        \\    return switch (list[0].kind) {
        \\        .id_result => 1,
        \\        .id_result_type => 2,
        \\        else => null,
        \\    };
        \\}
        \\
        \\pub fn instructionSize(comptime opcode: Opcode, ops: opcode.Operands()) usize {
        \\    return operandsSize(opcode.Operands(), ops) + 1;
        \\}
        \\
        \\fn operandsSize(comptime T: type, ops: T) usize {
        \\    const info = switch (@typeInfo(T)) {
        \\        .@"struct" => |info| info,
        \\        .void => return 0,
        \\        else => unreachable,
        \\    };
        \\    var total: usize = 0;
        \\    inline for (info.field_names, info.field_types) |name, ty| {
        \\        total += operandSize(ty, @field(ops, name));
        \\    }
        \\    return total;
        \\}
        \\
        \\fn operandSize(comptime T: type, operand: T) usize {
        \\    return switch (T) {
        \\        LiteralSpecConstantOpInteger => unreachable,
        \\        Id, LiteralInteger, LiteralExtInstInteger => 1,
        \\        LiteralString => @divCeil(operand.len + 1, @sizeOf(Word)),
        \\        LiteralContextDependentNumber => switch (operand) {
        \\            .int32, .uint32, .float32 => 1,
        \\            .int64, .uint64, .float64 => 2,
        \\        },
        \\        PairLiteralIntegerIdRef, PairIdRefLiteralInteger, PairIdRefIdRef => 2,
        \\        else => switch (@typeInfo(T)) {
        \\            .@"enum" => 1,
        \\            .optional => |info| if (operand) |child| operandSize(info.child, child) else 0,
        \\            .pointer => |info| blk: {
        \\                assert(info.size == .slice);
        \\                var total: usize = 0;
        \\                for (operand) |item| total += operandSize(info.child, item);
        \\                break :blk total;
        \\            },
        \\            .@"struct" => |struct_info| {
        \\                if (struct_info.layout == .@"bitpack") return 1;
        \\                var total: usize = 0;
        \\                inline for (struct_info.field_names, struct_info.field_types) |name, ty| {
        \\                    switch (@typeInfo(ty)) {
        \\                        .optional => |info| if (@field(operand, name)) |child| {
        \\                            total += operandsSize(info.child, child);
        \\                        },
        \\                        .bool, .int => {},
        \\                        else => unreachable,
        \\                    }
        \\                }
        \\                return total + 1;
        \\            },
        \\            .@"union" => switch (operand) {
        \\                inline else => |op, tag| operandsSize(@FieldType(T, @tagName(tag)), op) + 1,
        \\            },
        \\            else => unreachable,
        \\        },
        \\    };
        \\}
        \\};
        \\
    );
}

fn renderOperandKinds(
    arena: Allocator,
    writer: *std.Io.Writer,
    kinds: []const OperandKind,
    extended_operand_kinds: ExtendedOperandKindSet,
) !void {
    for (kinds) |kind| {
        switch (kind.category) {
            .ValueEnum => try renderValueEnum(arena, writer, kind, extended_operand_kinds),
            .BitEnum => try renderBitEnum(arena, writer, kind, extended_operand_kinds),
            else => {},
        }
    }
}

fn renderValueEnum(
    arena: Allocator,
    writer: *std.Io.Writer,
    enumeration: OperandKind,
    extended_operand_kinds: ExtendedOperandKindSet,
) !void {
    const enumerants = enumeration.enumerants orelse return error.InvalidRegistry;
    var enum_map: std.array_hash_map.Auto(u32, usize) = .empty;
    try enum_map.ensureTotalCapacity(arena, enumerants.len);
    var aliases: std.ArrayList(struct { enumerant: usize, alias: usize }) = .empty;
    try aliases.ensureTotalCapacity(arena, enumerants.len);

    for (enumerants, 0..) |e, i| {
        const value: u31 = switch (e.value) {
            .int => |value| value,
            .bitflag => |value| try std.fmt.parseInt(u31, value, 10),
        };
        const result = enum_map.getOrPutAssumeCapacity(value);
        if (!result.found_existing) {
            result.value_ptr.* = i;
            continue;
        }

        const existing = enumerants[result.value_ptr.*];
        const tag_index = std.mem.findDiff(u8, e.enumerant, existing.enumerant).?;
        const enum_priority = tagPriorityScore(e.enumerant[tag_index..]);
        const existing_priority = tagPriorityScore(existing.enumerant[tag_index..]);
        if (enum_priority < existing_priority) {
            aliases.appendAssumeCapacity(.{ .enumerant = result.value_ptr.*, .alias = i });
            result.value_ptr.* = i;
        } else {
            aliases.appendAssumeCapacity(.{ .enumerant = i, .alias = result.value_ptr.* });
        }
    }
    try writer.print("pub const {f} = enum(u32) {{\n", .{fmtId(enumeration.kind, false)});

    const enum_indices = enum_map.values();
    for (enum_indices) |i| {
        const e = enumerants[i];
        switch (e.value) {
            .int => |value| try writer.print("{f} = {},\n", .{ fmtId(e.enumerant, true), value }),
            .bitflag => |value| try writer.print("{f} = {s},\n", .{ fmtId(e.enumerant, true), value }),
        }
    }
    try writer.writeByte('\n');

    for (aliases.items) |alias| {
        try writer.print("pub const {f} = {f}.{f};\n", .{
            fmtId(enumerants[alias.enumerant].enumerant, true),
            fmtId(enumeration.kind, false),
            fmtId(enumerants[alias.alias].enumerant, true),
        });
    }

    if (eql(u8, "Capability", enumeration.kind)) {
        try writer.writeAll(
            \\
            \\pub fn dependencyExtensions(self: Capability) []const Extension {
            \\    return switch (self) {
        );
        for (enum_indices) |i| {
            const e = enumerants[i];
            const minor = if (e.version.?[0] == 'N') '0' else e.version.?[2];
            try writer.print("\n.{f} => &.{{", .{fmtId(e.enumerant, true)});
            var comma = if (minor != '0') b: {
                try writer.print(".v1_{c}", .{minor});
                break :b true;
            } else false;
            for (e.extensions) |extension| {
                if (!isAllowedExtension(extension)) continue;
                if (comma) try writer.writeAll(", ");
                try writer.print(".{s}", .{extension});
                comma = true;
            }
            try writer.writeAll("},");
        }
        try writer.writeAll(
            \\    };
            \\}
            \\
            \\pub fn dependencyCapabilities(self: Capability) []const Capability {
            \\    return switch (self) {
        );
        var by_name: std.StringHashMapUnmanaged(u31) = .empty;
        for (enumerants) |e| {
            const value: u31 = switch (e.value) {
                .int => |value| value,
                .bitflag => |value| try std.fmt.parseInt(u31, value, 10),
            };
            try by_name.putNoClobber(arena, e.enumerant, value);
            for (e.aliases) |alias| try by_name.putNoClobber(arena, alias, value);
        }
        for (enum_indices) |i| {
            const e = enumerants[i];
            try writer.print("\n.{f} => &.{{", .{fmtId(e.enumerant, true)});
            var comma = false;
            for (e.capabilities) |name| {
                if (comma) try writer.writeAll(", ");
                try writer.print(".{f}", .{fmtId(enumerants[enum_map.get(by_name.get(name).?).?].enumerant, true)});
                comma = true;
            }
            try writer.writeAll("},");
        }
        try writer.writeAll("};}};\n");
        return;
    }

    if (!extended_operand_kinds.contains(enumeration.kind)) return writer.writeAll("};\n");
    try writer.print("\npub const Extended = union({f}) {{\n", .{fmtId(enumeration.kind, false)});
    for (enum_indices) |i| try renderOperand(
        writer,
        .@"union",
        enumerants[i].enumerant,
        enumerants[i].parameters,
        extended_operand_kinds,
        true,
    );
    try writer.writeAll("};\n};\n");
}

fn renderBitEnum(
    arena: Allocator,
    writer: *std.Io.Writer,
    enumeration: OperandKind,
    extended_operand_kinds: ExtendedOperandKindSet,
) !void {
    const enumerants = enumeration.enumerants orelse return error.InvalidRegistry;
    var aliases: std.ArrayList(struct { flag: usize, alias: u5 }) = .empty;
    try aliases.ensureTotalCapacity(arena, enumerants.len);
    var flags_by_bitpos: [32]?usize = @splat(null);

    try writer.print("pub const {f} = bitpack struct(Word) {{\n", .{fmtId(enumeration.kind, false)});
    for (enumerants, 0..) |e, i| {
        if (e.value != .bitflag) return error.InvalidRegistry;

        const value = try std.fmt.parseInt(u31, e.value.bitflag, 0);
        if (value == 0) continue;
        if (eql(u8, e.enumerant, "FlagIsPublic")) continue;

        assert(@popCount(value) == 1);
        const bitpos = std.math.log2_int(u32, value);
        if (flags_by_bitpos[bitpos]) |*existing| {
            const tag_index = std.mem.findDiff(u8, e.enumerant, enumerants[existing.*].enumerant).?;
            const enum_priority = tagPriorityScore(e.enumerant[tag_index..]);
            const existing_priority = tagPriorityScore(enumerants[existing.*].enumerant[tag_index..]);
            if (enum_priority < existing_priority) {
                aliases.appendAssumeCapacity(.{ .flag = existing.*, .alias = bitpos });
                existing.* = i;
            } else {
                aliases.appendAssumeCapacity(.{ .flag = i, .alias = bitpos });
            }
        } else {
            flags_by_bitpos[bitpos] = i;
        }
    }

    var bitpos: usize = 0;
    while (bitpos < flags_by_bitpos.len) {
        const flag_index = flags_by_bitpos[bitpos] orelse {
            bitpos = try renderReservedBits(writer, flags_by_bitpos, bitpos);
            continue;
        };
        try writer.print("{f}: bool = false,\n", .{fmtId(enumerants[flag_index].enumerant, true)});
        bitpos += 1;
    }
    try writer.writeByte('\n');

    for (aliases.items) |alias| {
        try writer.print("pub const {f}: {f} = .{{.{f} = true}};\n", .{
            fmtId(enumerants[alias.flag].enumerant, true),
            fmtId(enumeration.kind, false),
            fmtId(enumerants[flags_by_bitpos[alias.alias].?].enumerant, true),
        });
    }

    if (!extended_operand_kinds.contains(enumeration.kind)) return writer.writeAll("};\n");
    try writer.print("\npub const Extended = struct {{\n", .{});

    bitpos = 0;
    while (bitpos < flags_by_bitpos.len) {
        const flag_index = flags_by_bitpos[bitpos] orelse {
            bitpos = try renderReservedBits(writer, flags_by_bitpos, bitpos);
            continue;
        };
        const e = enumerants[flag_index];
        try renderOperand(writer, .mask, e.enumerant, e.parameters, extended_operand_kinds, true);
        bitpos += 1;
    }
    try writer.writeAll("};\n};\n");
}

fn renderReservedBits(writer: *std.Io.Writer, flags_by_bitpos: [32]?usize, start: usize) !usize {
    var end = start + 1;
    while (end < flags_by_bitpos.len and flags_by_bitpos[end] == null) end += 1;
    if (end == start + 1) {
        try writer.print("_reserved_bit_{}: bool = false,\n", .{start});
    } else {
        try writer.print("_reserved_bits_{}_to_{}: u{} = 0,\n", .{ start, end - 1, end - start });
    }
    return end;
}

fn renderOperand(
    writer: *std.Io.Writer,
    kind: enum { @"union", instruction, mask },
    field_name: []const u8,
    parameters: []const Operand,
    extended_operand_kinds: ExtendedOperandKindSet,
    snake_case: bool,
) !void {
    if (kind == .instruction) try writer.writeByte('.');
    try writer.print("{f}", .{fmtId(field_name, snake_case)});
    if (parameters.len == 0) return switch (kind) {
        .@"union" => writer.writeAll(",\n"),
        .instruction => writer.writeAll(" => void,\n"),
        .mask => writer.writeAll(": bool = false,\n"),
    };
    try writer.writeAll(if (kind == .instruction) " => " else ": ");
    if (kind == .mask) try writer.writeByte('?');
    try writer.writeAll("struct {");
    for (parameters, 0..) |param, i| {
        if (i != 0) try writer.writeAll(", ");
        try renderFieldName(writer, parameters, i);
        try writer.writeAll(": ");
        if (param.quantifier) |q| switch (q) {
            .@"?" => try writer.writeByte('?'),
            .@"*" => try writer.writeAll("[]const "),
        };
        if (startsWith(u8, param.kind, "Id")) {
            _ = try writer.write("Id");
        } else {
            try writer.print("{f}", .{fmtId(param.kind, false)});
        }
        if (extended_operand_kinds.contains(param.kind)) try writer.writeAll(".Extended");
        if (param.quantifier) |q| switch (q) {
            .@"?" => try writer.writeAll(" = null"),
            .@"*" => try writer.writeAll(" = &.{}"),
        };
    }
    try writer.writeAll("}");
    if (kind == .mask) try writer.writeAll(" = null");
    try writer.writeAll(",\n");
}

fn renderFieldName(writer: *std.Io.Writer, operands: []const Operand, field_index: usize) !void {
    const operand = operands[field_index];
    const name = trim(u8, operand.name, "'~");
    if (name.len != 0) derive_from_kind: {
        for (name) |c| switch (c) {
            'a'...'z', '0'...'9', 'A'...'Z', ' ', '~' => continue,
            else => break :derive_from_kind,
        };
        try writer.print("{f}", .{fmtId(name, true)});
        return;
    }
    try writer.print("{f}", .{fmtId(operand.kind, true)});
    for (operands, 0..) |other, i| {
        if (i != field_index and eql(u8, operand.kind, other.kind)) {
            try writer.print("_{}", .{field_index});
            break;
        }
    }
}

fn extendedOperandKinds(arena: Allocator, kinds: []const OperandKind) !ExtendedOperandKindSet {
    var map: ExtendedOperandKindSet = .empty;
    try map.ensureTotalCapacity(arena, @as(u32, @intCast(kinds.len)));
    for (kinds) |kind| {
        const enumerants = kind.enumerants orelse continue;
        for (enumerants) |e| {
            if (e.parameters.len != 0) break;
        } else continue;
        map.putAssumeCapacity(kind.kind, {});
    }
    return map;
}

fn isAllowedCapability(name: []const u8) bool {
    if (std.mem.find(u8, name, "Provisional") != null) return false;
    const last = name[name.len - 1];
    if (ascii.isLower(last) or ascii.isDigit(last)) return true;
    for (allowed_vendors) |vendor| if (std.mem.endsWith(u8, name, vendor)) return true;
    return false;
}

fn isAllowedExtension(name: []const u8) bool {
    const spv_prefix = "SPV_";
    if (!startsWith(u8, name, spv_prefix)) return false;
    const tail = name[spv_prefix.len..];
    for (allowed_vendors) |vendor| {
        if (startsWith(u8, tail, vendor) and tail.len > vendor.len and tail[vendor.len] == '_') {
            return true;
        }
    }
    return false;
}

fn isEnabled(version: ?[]const u8, capabilities: []const []const u8, extensions: []const []const u8) bool {
    if (version) |v| if (!eql(u8, v, "None")) return true;
    if (extensions.len != 0) {
        for (extensions) |ext| if (isAllowedExtension(ext)) return true;
        return false;
    }
    if (capabilities.len == 0) return true;
    for (capabilities) |cap| if (isAllowedCapability(cap)) return true;
    return false;
}

fn keepEnabled(instructions: *[]Instruction, kinds: []OperandKind) void {
    var kept: usize = 0;
    for (instructions.*) |inst| {
        if (inst.provisional) continue;
        if (!isEnabled(inst.version, inst.capabilities, inst.extensions)) continue;
        instructions.*[kept] = inst;
        kept += 1;
    }
    instructions.* = instructions.*[0..kept];
    for (kinds) |*kind| {
        const enumerants = kind.enumerants orelse continue;
        var kept_enumerants: usize = 0;
        for (enumerants) |e| {
            if (e.provisional) continue;
            if (eql(u8, kind.kind, "Capability")) {
                if (!isEnabled(e.version, &.{}, e.extensions)) continue;
                if (std.mem.find(u8, e.enumerant, "Provisional") != null) continue;
            } else if (!isEnabled(e.version, e.capabilities, e.extensions)) continue;
            enumerants[kept_enumerants] = e;
            kept_enumerants += 1;
        }
        kind.enumerants = enumerants[0..kept_enumerants];
    }
}

fn tagPriorityScore(tag: []const u8) u8 {
    if (tag.len == 0) return 1;
    if (eql(u8, tag, "EXT")) return 2;
    if (eql(u8, tag, "KHR")) return 3;
    return 4;
}
