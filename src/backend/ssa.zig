const std = @import("std");
const frontend = @import("frontend");
const middle = @import("middle");

const Allocator = std.mem.Allocator;

const TokenIndex = frontend.token.TokenIndex;

const nod = frontend.node;
const Node = nod.Node;
const NodeIndex = nod.NodeIndex;
const invalid_node = nod.invalid_node;

const Ast = frontend.ast.Ast;

const sem = middle.semantic;

const in = middle.interner;
const Interner = in.Interner;
const IdentId = in.IdentId;
const InternPool = in.InternPool;
const Span = in.Span;

const Error = Allocator.Error;

pub const InstId = u32;
pub const invalid_inst = std.math.maxInt(InstId);

pub const BlockId = u32;
pub const invalid_block = std.math.maxInt(BlockId);

// Every basic block has zero or more ordinary instructions
// followed by exactly one terminator, except an unterminated
// block while CFG construction is in progress.
pub const Block = struct {
    first_inst: InstId,
    inst_count: u32,
};

pub const UnresolvedJump = struct {
    ident_id: IdentId,
    jump_id: InstId,
};

// TODO: Since we are handling removal of phi nodes
// in the optimization phase, we can use the
// inst idx of a phi instead of storing the block idx.
pub const IncompletePhi = struct {
    ident: IdentId,
    phi: InstId,
};

pub const BlockState = struct {
    definitions: std.array_hash_map.Auto(IdentId, InstId) = .empty,
    predecessors: std.ArrayList(BlockId) = .empty,
    incomplete_phis: std.ArrayList(IncompletePhi) = .empty,
    sealed: bool = false,

    pub fn deinit(state: *BlockState, allocator: Allocator) void {
        state.definitions.deinit(allocator);
        state.predecessors.deinit(allocator);
        state.incomplete_phis.deinit(allocator);
    }
};

// Not every Instruction needs to store TokenIndex
// for reporting errors.
// For every union data that can fail, insert TokenIndex.
pub const Inst = struct {
    tag: Tag,
    data: Data,

    pub const Tag = enum {
        // Constant
        constant,
        phi,

        // Escape Scope
        exit, // Terminates Program

        // Arithmetic
        add,
        sub,
        mul,
        div,

        // Inequalities
        eql,
        not_eql,
        less,
        less_or_eql,
        greater,
        greater_or_eql,
        bool_or,
        bool_and,

        // Terminators
        jump,
        branch,

        // Dialogue
        speaker,
        label,
        text,

        // Choices
        choice_option,
        choice,
    };

    pub const Data = union(enum) {
        none: void,
        boolean: bool,
        uint: u8,
        ident: IdentId,
        jump: BlockId,

        phi: struct {
            start: u32,
            len: u32,
        },

        // payload identifier are variable identifiers.
        pl_ident: struct {
            token: TokenIndex,
            ident: IdentId,
        },

        binary: struct {
            token: TokenIndex,
            lhs: InstId,
            rhs: InstId,
        },

        // Indexes into extra.
        branch: struct {
            cond: InstId,
            then_block: BlockId,
            else_block: BlockId,
        },

        range: Span,
    };
};

pub const GenSSA = struct {
    blocks: std.MultiArrayList(Block).Slice,
    instructions: []Inst,
    extra: []u32,

    pub fn deinit(ssa: *GenSSA, allocator: Allocator) void {
        ssa.blocks.deinit(allocator);
        allocator.free(ssa.instructions);
        allocator.free(ssa.extra);
    }
};

pub const Ssa = @This();

allocator: Allocator,
ast: *const Ast,
interner: *const Interner,

blocks: std.MultiArrayList(Block) = .empty,
instructions: std.ArrayList(Inst) = .empty,
// Extra stores phi nodes in the following format:
// [
//    predecessor BlockId 0, incoming InstId 0,
//    predecessor BlockId 1, incoming InstId 1,
//    ...
// ]
extra: std.ArrayList(u32) = .empty,

jump_blocks: std.array_hash_map.Auto(IdentId, BlockId) = .empty,

unresolved_jumps: std.ArrayList(UnresolvedJump) = .empty,
block_states: std.ArrayList(BlockState) = .empty,

current_block: u32 = 0,

text_ref: u32 = 0,

pub fn deinit(ssa: *Ssa) void {
    const allocator = ssa.allocator;
    ssa.blocks.deinit(allocator);
    ssa.instructions.deinit(allocator);
    ssa.extra.deinit(allocator);
    ssa.jump_blocks.deinit(allocator);
    ssa.unresolved_jumps.deinit(allocator);

    for (ssa.block_states.items) |*state| {
        state.deinit(allocator);
    }
    ssa.block_states.deinit(allocator);
}

pub fn generate(ssa: *Ssa) Error!GenSSA {
    // Root node in a post-traversal order is the last node.
    const root_node = ssa.ast.nodes.get(ssa.ast.nodes.len - 1);
    const range = root_node.data.range;

    // Start program.
    const block_id = try ssa.createBlock();
    try ssa.buildBlock(block_id, range.start, range.len);

    // Terminate final block
    // if (ssa.current_block != invalid_block) {
    //     _ = try ssa.emit(.exit, .none);
    // }
    _ = try ssa.emit(.exit, .none);

    for (ssa.unresolved_jumps.items) |unresolved| {
        const target = ssa.jump_blocks.get(unresolved.ident_id) orelse unreachable;
        ssa.instructions.items[unresolved.jump_id].data.jump = target;
    }

    return .{
        .blocks = ssa.blocks.toOwnedSlice(),
        .instructions = try ssa.instructions.toOwnedSlice(ssa.allocator),
        .extra = try ssa.extra.toOwnedSlice(ssa.allocator),
    };
}

fn getIdent(ssa: *Ssa, token_pos: TokenIndex) IdentId {
    const name = ssa.ast.source_file.tokenSlice(token_pos);
    return ssa.interner.getId(name) orelse unreachable;
}

fn nextText(ssa: *Ssa) u32 {
    const len = ssa.text_ref;
    ssa.text_ref += 1;
    return len;
}

fn toInstTag(tag: Node.Tag) Inst.Tag {
    return switch (tag) {
        .plus => .add,
        .minus => .sub,
        .mult => .mul,
        .div => .div,

        .plus_equal => .add,
        .minus_equal => .sub,
        .mult_equal => .mul,
        .div_equal => .div,

        .equal_equal => .eql,
        .not_equal => .not_eql,
        .less => .less,
        .less_or_equal => .less_or_eql,
        .greater => .greater,
        .greater_or_equal => .greater_or_eql,

        .bool_and => .bool_and,
        .bool_or => .bool_or,
        else => unreachable,
    };
}

fn isTerminator(tag: Inst.Tag) bool {
    return switch (tag) {
        .exit, .jump, .branch => true,
        else => false,
    };
}

fn isBlockTerminated(ssa: *const Ssa, block: BlockId) bool {
    const first = ssa.blocks.items(.first_inst)[block];
    const count = ssa.blocks.items(.inst_count)[block];

    if (count == 0) return false;

    const last = ssa.instructions.items[first + count - 1];
    return isTerminator(last.tag);
}

fn ensureTerminator(ssa: *Ssa, block: BlockId) Error!void {
    if (ssa.isBlockTerminated(block))
        return;

    ssa.current_block = block;
    _ = try ssa.emit(.exit, .none);
}

fn emit(ssa: *Ssa, tag: Inst.Tag, data: Inst.Data) Error!InstId {
    const inst_id: InstId = @intCast(ssa.instructions.items.len);

    try ssa.instructions.append(ssa.allocator, .{
        .tag = tag,
        .data = data,
    });

    ssa.blocks.items(.inst_count)[ssa.current_block] += 1;
    return inst_id;
}

fn emitJump(ssa: *Ssa, token_pos: TokenIndex) Error!InstId {
    const ident_id = ssa.getIdent(token_pos);

    const jump_id = try ssa.emit(.jump, .{
        .jump = invalid_block,
    });

    if (ssa.jump_blocks.get(ident_id)) |label_block| {
        ssa.instructions.items[jump_id].data.jump = label_block;
    } else {
        try ssa.unresolved_jumps.append(ssa.allocator, .{
            .ident_id = ident_id,
            .jump_id = jump_id,
        });
    }

    return jump_id;
}

fn addPhi(ssa: *Ssa) Error!InstId {
    const start: u32 = @intCast(ssa.extra.items.len);
    return ssa.emit(.phi, .{
        .phi = .{ .start = start, .len = 0 }
    });
}

fn addPhiOperand(ssa: *Ssa, phi: InstId, pred: BlockId, value: InstId) Error!void {
    try ssa.extra.appendSlice(ssa.allocator, &.{ pred, value });

    ssa.instructions.items[phi].data.phi.len += 1;
}

fn evalValue(ssa: *Ssa, node: Node) Error!InstId {
    const token_pos = node.token_pos;
    switch (node.tag) {
        .number => {
            const text = ssa.ast.source_file.tokenSlice(token_pos);
            const num = std.fmt.parseInt(u8, text, 10) catch unreachable;

            return ssa.emit(.constant, .{ .uint = num });
        },
        .var_ident => {
            const ident = ssa.getIdent(token_pos);
            return ssa.readVariable(ssa.current_block, ident);
        },
        .string => {
            const text_id = ssa.nextText();
            const span = ssa.interner.text_spans.items[text_id];
            return ssa.emit(.text, .{
                .range = .{ .start = span.start, .len = span.len }
            });
        },

        else => {},
    }

    const tag = toInstTag(node.tag);
    return ssa.evalBinary(tag, node);
}

fn evalBinary(ssa: *Ssa, tag: Inst.Tag, node: Node) Error!InstId {
    const children = node.data.node_and_node;

    const left_node = ssa.ast.nodes.get(children.@"0");
    const right_node = ssa.ast.nodes.get(children.@"1");
    const lhs = try ssa.evalValue(left_node);
    const rhs = try ssa.evalValue(right_node);

    return ssa.emit(tag, .{
        .binary = .{
            .token = node.token_pos,
            .lhs = lhs,
            .rhs = rhs,
        }
    });
}

fn createBlock(ssa: *Ssa) Error!BlockId {
    const block_id: BlockId = @intCast(ssa.blocks.len);

    try ssa.blocks.append(ssa.allocator, .{
        // first_inst may be modified depending on the ssa.
        .first_inst = @intCast(ssa.instructions.items.len),
        .inst_count = 0,
    });

    try ssa.block_states.append(ssa.allocator, .{});

    return block_id;
}

fn beginBlock(ssa: *Ssa, block: BlockId) void {
    ssa.current_block = block;
    ssa.blocks.items(.first_inst)[block] = @intCast(ssa.instructions.items.len);
    ssa.blocks.items(.inst_count)[block] = 0;
}

fn buildBlock(ssa: *Ssa, block: BlockId, start: u32, len: u32) Error!void {
    ssa.beginBlock(block);

    try ssa.stmtList(start, len);
}

fn writeVariable(ssa: *Ssa, block: BlockId, ident: IdentId, value: InstId) Error!void {
    try ssa.block_states.items[block].definitions.put(
        ssa.allocator, ident, value
    );
}

fn readVariable(ssa: *Ssa, block: BlockId, ident: IdentId) Error!InstId {
    const state = &ssa.block_states.items[block];

    if (state.definitions.get(ident)) |value| {
        return value;
    }

    return ssa.readVariableRecursive(block, ident);
}

fn readVariableRecursive(ssa: *Ssa, block: BlockId, ident: IdentId) Error!InstId {
    const state = &ssa.block_states.items[block];

    if (!state.sealed) {
        const phi = try ssa.addPhi();

        try ssa.writeVariable(block, ident, phi);
        try state.incomplete_phis.append(ssa.allocator, .{
            .ident = ident,
            .phi = phi,
        });
        return phi;
    }

    if (state.predecessors.items.len == 0) {
        // Undefined variable.
        // Return an error
        return 0;
    }

    if (state.predecessors.items.len == 1) {
        const value = try ssa.readVariable(state.predecessors.items[0], ident);
        try ssa.writeVariable(block, ident, value);

        return value;
    }

    const phi = try ssa.addPhi();

    // IMPORTANT: install the phi before recursively reading
    // predecessors. This prevents infinite recursion in loops.
    try ssa.writeVariable(block, ident, phi);

    for (state.predecessors.items) |pred| {
        const value = try ssa.readVariable(pred, ident);
        try ssa.addPhiOperand(phi, pred, value);
    }

    return phi;
}

fn sealBlock(ssa: *Ssa, block: BlockId) Error!void {
    const state = &ssa.block_states.items[block];

    state.sealed = true;

    for (state.incomplete_phis.items) |incomplete| {
        for (state.predecessors.items) |pred| {
            const value = try ssa.readVariable(pred, incomplete.ident);
            try ssa.addPhiOperand(incomplete.phi, pred, value);
        }
    }

    state.incomplete_phis.clearRetainingCapacity();
}

fn addPredecessor(ssa: *Ssa, block: BlockId, predecessor: BlockId) Error!void {
    try ssa.block_states.items[block].predecessors.append(ssa.allocator, predecessor);
}

fn stmtList(ssa: *Ssa, start: u32, len: u32) Error!void {
    var i: u32 = start;
    const end = start + len;

    while (i < end) {
        const node_idx = ssa.ast.extra_data[i];
        const node = ssa.ast.nodes.get(node_idx);

        if (node.tag != .choice) {
            try ssa.addStmt(node);
            i += 1;
            continue;
        }

        // const choice_len = ssa.choiceGroupLen(i, end);
        //
        // if (choice_len > 1) {
        //     try ssa.addChoiceGroup(i, choice_len);
        // }

        // i += choice_len;
    }
}

// Choice group is guaranteed to be less than 5 choices.
fn choiceGroupLen(ssa: *Ssa, start: u32, end: u32) u32 {
    var i: u32 = start;
    while (i < end) {
        const extra_idx = ssa.ast.extra_data[i];
        const node = ssa.ast.nodes.get(extra_idx);

        if (node.tag != .choice)
            break;

        i += 1;
    }

    return i - start;
}

fn addStmt(ssa: *Ssa, node: Node) Error!void {
    try switch (node.tag) {
        // Non-block stmts 
        .declar_stmt, .assign => ssa.addStore(node),

        .exit => _ = try ssa.emit(.exit, .none),

        .plus_equal => ssa.addArith(node, .add),
        .minus_equal => ssa.addArith(node, .sub),
        .mult_equal => ssa.addArith(node, .mul),
        .div_equal => ssa.addArith(node, .div),

        .dialogue => ssa.addDialogue(node),

        // TODO: Implement them properly.
        // Blocks
        .label => ssa.addLabel(node),
        .if_stmt => ssa.addBranch(node),
        else => unreachable,
    };
}

fn addStore(ssa: *Ssa, node: Node) Error!void {
    const decl = node.data.node_and_node;

    const ident_node = ssa.ast.nodes.get(decl.@"0");
    const value_node = ssa.ast.nodes.get(decl.@"1");

    const ident = ssa.getIdent(ident_node.token_pos);
    const value = try ssa.evalValue(value_node);

    try ssa.writeVariable(ssa.current_block, ident, value);
}

fn addArith(ssa: *Ssa, node: Node, comptime tag: Inst.Tag) Error!void {
    const value_idx = node.data.node_and_node.@"1";
    const value_node = ssa.ast.nodes.get(value_idx);

    const ident = ssa.getIdent(value_node.token_pos);

    const lhs = try ssa.readVariable(ssa.current_block, ident);
    const rhs = try ssa.evalValue(value_node);

    const value = try ssa.emit(tag, .{
        .binary = .{
            .token = node.token_pos,
            .lhs = lhs,
            .rhs = rhs
        }
    });

    try ssa.writeVariable(ssa.current_block, ident, value);
}

fn addDialogue(ssa: *Ssa, node: Node) Error!void {
    const range = node.data.range;

    const speaker_node = ssa.ast.nodes.get(ssa.ast.extra_data[range.start]);
    var speaker: InstId = invalid_inst;

    if (speaker_node.tag != .anonymous) {
        const ident_id = ssa.getIdent(speaker_node.token_pos);
        speaker = try ssa.emit(.speaker, .{
            .ident = ident_id,
        });
    }

    return try ssa.addDialogueParts(range.start, range.len);
}

fn addDialogueParts(ssa: *Ssa, start: u32, len: u32) Error!void {
    const end = start + len;
    for (start + 1..end - 1) |idx| {
        const text_idx = ssa.ast.extra_data[idx];
        const text_node = ssa.ast.nodes.get(text_idx);
        _ = try ssa.evalValue(text_node);
    }

    const jump_idx = ssa.ast.extra_data[end - 1];

    if (jump_idx == invalid_inst)
        return;

    _ = try ssa.emitJump(ssa.ast.nodes.get(jump_idx).token_pos);

    const new_block = try ssa.createBlock();
    ssa.beginBlock(new_block);
}

fn addLabel(ssa: *Ssa, node: Node) Error!void {
    // Terminate the preceding block
    try ssa.ensureTerminator(ssa.current_block);

    const label = ssa.getIdent(node.token_pos);
    const block = try ssa.createBlock();
    try ssa.jump_blocks.putNoClobber(ssa.allocator, label, block);

    const range = node.data.range;
    try ssa.buildBlock(block, range.start, range.len);
}

// TODO: If the only difference between ssa and SSA is the phi node
// for my interpreter, then it is a waste of time copying almost all
// instructions from ssa to SSA and making slight or no changes.
//
// It is more efficient to generate the phi node here.
fn addBranch(ssa: *Ssa, node: Node) Error!void {
    const current = ssa.current_block;
    const range = node.data.range;
    const start = range.start;
    
    const cond_extra = ssa.ast.extra_data[start];
    const then_extra = ssa.ast.extra_data[start + 1];
    const else_extra = ssa.ast.extra_data[start + 2];

    const cond_node = ssa.ast.nodes.get(cond_extra);
    const cond = try ssa.evalValue(cond_node);

    const then_block = try ssa.createBlock();

    const has_else = else_extra != invalid_inst;
    const else_block = if (has_else)
        try ssa.createBlock()
    else
        invalid_block;

    const merge_block = try ssa.createBlock();

    // Current block branches to then / else blocks
    _ = try ssa.emit(.branch, .{
        .branch = .{
            .cond = cond,
            .then_block = then_block,
            .else_block = if (has_else) else_block else merge_block,
        }
    });

    // === THEN BLOCK ===
    const then_reaches = try ssa.buildBranchBlock(then_extra, then_block, merge_block);

    try ssa.addPredecessor(then_block, current);
    try ssa.sealBlock(then_block);

    if (then_reaches)
        try ssa.addPredecessor(merge_block, then_block);

    // === ELSE BLOCK ===
    var else_reaches = !has_else;

    if (has_else) {
        else_reaches = try ssa.buildBranchBlock(else_extra, else_block, merge_block);

        try ssa.addPredecessor(else_block, current);
        try ssa.sealBlock(else_block);

        if (else_reaches)
            try ssa.addPredecessor(merge_block, else_block);
    } else {
        // The else condition reaches to the merge block directly.
        try ssa.addPredecessor(merge_block, current);
    }

    // === MERGE ===
    if (!then_reaches and !else_reaches) {
        // Both paths terminate.
        // There is no reachable continuation.
        ssa.current_block = invalid_block;
        return;
    }

    ssa.beginBlock(merge_block);
    try ssa.sealBlock(merge_block);
}

fn buildBranchBlock(ssa: *Ssa, extra_idx: u32, block: BlockId, merge_block: BlockId) Error!bool {
    const node = ssa.ast.nodes.get(extra_idx);
    const range = node.data.range;

    try ssa.buildBlock(block, range.start, range.len);

    if (ssa.isBlockTerminated(block))
        return false;

    _ = try ssa.emit(.jump, .{ .jump = merge_block });
    return true;
}

// fn addChoiceGroup(ssa: *Ssa, start: u32, len: u32) Error!void {
//     const end = start + len;
//     const choice_blocks = try ssa.allocator.alloc(BlockId, len);
//     defer ssa.allocator.free(choice_blocks);
//
//     const continuation = try ssa.createBlock();
//
//     for (choice_blocks) |*block| {
//         block.* = try ssa.createBlock();
//     }
//
//     // === MENU CONTENT ===
//     for (start .. end) |i| {
//         const extra_idx = ssa.ast.extra_data[i];
//         const node = ssa.ast.nodes.get(extra_idx);
//         const range = node.data.range;
//
//         // Mark the beginning of a new option
//         _ = try ssa.emit(.choice_option, .none);
//         try ssa.handleChoiceText(range.start, range.len);
//     }
//
//     // Display the options and wait for a valid selection.
//     const selected = try ssa.emit(.choice, .{
//         .uint = @intCast(len)
//     });
//
//     // === DISPATCH ===
//     for (0 .. len - 1) |i| {
//         const expected = try ssa.emit(.constant, .{
//             .uint = @intCast(i + 1)
//         });
//
//         const choice_node_idx = ssa.ast.extra_data[start + i];
//         const choice_node = ssa.ast.nodes.get(choice_node_idx);
//
//         const matches = try ssa.emit(.eql, .{
//             .binary = .{
//                 .token = choice_node.token_pos,
//                 .lhs = selected,
//                 .rhs = expected,
//             }
//         });
//
//         const next_check = try ssa.createBlock();
//
//         _ = try ssa.emit(.branch, .{
//             .branch = .{
//                 .cond = matches,
//                 .then_block = choice_blocks[i],
//                 .else_block = next_check,
//             }
//         });
//
//         ssa.beginBlock(next_check);
//     }
//
//     // The final option is the remaining valid selection.
//     _ = try ssa.emit(.jump, .{
//         .jump = choice_blocks[len - 1],
//     });
//
//     // === OPTION DESTINATIONS ===
//     for (0 .. len) |i| {
//         const node_idx = ssa.ast.extra_data[start + i];
//         const node = ssa.ast.nodes.get(node_idx);
//         const range = node.data.range;
//
//         const goto_idx = ssa.ast.extra_data[
//             range.start + range.len - 1
//         ];
//
//         ssa.beginBlock(choice_blocks[i]);
//
//         if (goto_idx != invalid_node) {
//             _ = try ssa.emitJump();
//         } else {
//             _ = try ssa.emit(.jump, .{
//                 .jump = continuation,
//             });
//         }
//     }
//
//     // Continue generating subsequent statements here.
//     ssa.beginBlock(continuation);
// }
//
// fn handleChoiceText(ssa: *Ssa, start: u33, len: u32) Error!void {
//     const end = start + len;
//     for (start + 1..end - 1) |idx| {
//         const text_idx = ssa.ast.extra_data[idx];
//         const text_node = ssa.ast.nodes.get(text_idx);
//         _ = try ssa.evalValue(text_node);
//     }
// }
