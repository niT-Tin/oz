//! Modal editing state machine: Normal/Insert/Visual/Visual Line/Visual
//! Block/Command (DESIGN.md §6). Parses a key into an action/motion/op,
//! tracking count prefixes and pending operators. Pure logic — it never
//! touches a document; the caller executes the returned Result.
//!
//! Semantics (vim-style, M0 scope):
//! - count prefix: digits 1-9 start a count, 0-9 extend it. A bare '0' (no
//!   count pending) is the line_start_bol motion, never the start of a count
//!   ("10" is count ten, not 0+1). The same rule applies while an operator is
//!   pending, so "d0" deletes to column 0 while "d10w" is delete 10 words.
//!   Counts on opposite sides of an operator multiply: "2d3w" deletes 6 words.
//! - operator pending: d/c/y wait for a motion; repeating the same key
//!   (dd/cc/yy) is a whole-line operation (op_motion, line-wise).
//! - motions: plain movement keys → Result.motion; f/F/t/T wait for a target
//!   char (Result.motion with args.ch) and remember (motion, ch) in
//!   state.motion_args.last for ';'/',' repeat; gg/ge come from a 'g' prefix.
//! - actions: u / . / : / i / a / o / v / ... → Result.action (':' is
//!   Result.command_mode).
//! - exclusive_end: character-wise motions (w/e/b/h/l/f/t/... ) → true,
//!   line-wise motions (gg/G/{/}/j/k/...) → false.
//! - insert mode: Esc/Ctrl-c → Result.to_normal; 'j' then 'k' → to_normal
//!   (the 'k' is NOT inserted — the caller only inserts chars reported back
//!   as `.action` with action == `.insert_char`); any other key not in the
//!   insert keymap comes back as `.action { .insert_char }`.
//! - mode transitions: emitting an insert/visual action updates state.mode;
//!   emitting to_normal sets mode = .normal; ':' sets mode = .command.
//! - '.' repeat: keep the last repeatable edit and its count across yanks,
//!   navigation, and other read-only commands.
const std = @import("std");
const vaxis = @import("vaxis");
const KeyEvent = @import("key_event.zig");
const Motion = @import("motion.zig");
const TextObject = @import("text_object.zig");

pub const Mode = enum {
    normal,
    insert,
    visual_char,
    visual_line,
    visual_block,
    command,
};

/// Operator + motion fields shared by Result.op_motion and the '.' repeat
/// snapshot (a named type so both can reference the same struct).
pub const OpMotion = struct {
    op: KeyEvent.ActionId,
    motion: Motion.Motion,
    args: Motion.Args,
    count: u32,
    exclusive_end: bool,
    /// vim inclusive motions include the target character (see motion).
    inclusive: bool = false,
    text_object: ?TextObject.Kind = null,
};

/// Payload of Result.macro (q{reg} / [count]@{reg}). `reg` is the register
/// letter (a-z); '@' means "the last played register" (from @@) — only the
/// caller knows the playback history, so it resolves the sentinel.
pub const MacroOp = struct {
    op: enum { record, play },
    reg: u8,
    count: u32 = 1,
};

/// Snapshot of the last repeatable edit, replayed by '.'.
pub const Repeat = union(enum) {
    /// Plain action (x, ~, p, …) with its count.
    action: struct { action: KeyEvent.ActionId, count: u32 },
    /// Operator + motion (dw, dd, ci(, …) — re-resolved at the new cursor.
    op: OpMotion,
};

/// What the caller should do after feeding one key.
pub const Result = union(enum) {
    /// Key swallowed (pending count/operator/sequence); nothing to execute.
    pending,
    /// Execute a plain action with `count` (>=1).
    ///
    /// Note: unbound insert-mode keys are reported as `.action` with action
    /// == `.insert_char` — the caller inserts the very key it fed to handle()
    /// (the caller always has it in hand). This deliberately does NOT add a
    /// new Result variant, so existing exhaustive `switch (res)` sites (e.g.
    /// main.zig) keep compiling; the insert_char semantics live in ActionId.
    action: struct { action: KeyEvent.ActionId, count: u32 },
    /// Execute a motion (bare or after operator). `exclusive_end` is true for
    /// character-wise operator targets (d/motion excludes the end char, like
    /// vim), false for line-wise motions.
    motion: struct {
        motion: Motion.Motion,
        args: Motion.Args,
        count: u32,
        exclusive_end: bool,
        /// vim inclusive motions ($, e, ge, f, F, t, %): the operator target
        /// INCLUDES the character at the target. Natural-exclusive motions
        /// (w/b/h/l/T/^/0) stay half-open [start, target).
        inclusive: bool = false,
    },
    /// Operator + motion combo (d{motion}): apply operator over the range.
    /// Whole-line ops (dd/cc/yy) come back with motion == .line_start and
    /// exclusive_end == false — a sentinel for "count whole lines" that the
    /// caller must special-case (it is unambiguous: d0 is .line_start_bol,
    /// d^ is .line_start with exclusive_end == true).
    /// When `text_object` is set (diw / ci( / yaw …) the motion fields are
    /// unused; the caller resolves the text object at the cursor instead.
    op_motion: OpMotion,
    /// Enter command mode (from ':'), with the leading char already consumed.
    command_mode,
    /// Enter command mode as a buffer search (from '/' or '?') — same
    /// cmdline, different prompt and Enter semantics (DESIGN.md §6.7).
    search_mode: enum { forward, backward },
    /// Exit insert/visual mode back to normal (jk / Esc).
    to_normal,
    /// Surround operation (ys/ds/cs, DESIGN.md §1.3). For `add` the range is
    /// the stored motion / text object; for delete/change the caller resolves
    /// the delimiters around the cursor.
    surround: struct {
        op: enum { add, delete, change },
        ch: u8,
        motion: ?Motion.Motion = null,
        args: Motion.Args = .{},
        count: u32 = 1,
        exclusive_end: bool = true,
        text_object: ?TextObject.Kind = null,
    },
    /// Align lines by a delimiter (ga{motion}{char} / visual-ga{char}).
    /// The caller aligns the lines covered by the stored range (or the visual
    /// selection) on the first `char` of each line.
    align_lines: struct {
        char: u8,
        motion: ?Motion.Motion = null,
        args: Motion.Args = .{},
        count: u32 = 1,
        text_object: ?TextObject.Kind = null,
        selection: bool = false, // visual-mode ga: align the selection
    },
    /// Keyboard macro (vim q/@): start recording into register `reg`, or
    /// replay register `reg` `count` times. Whether a recording is ALREADY
    /// running (and hence a bare 'q' means stop) is caller state — the App
    /// intercepts the stop key before it reaches this state machine.
    macro: MacroOp,
};

/// Pending surround sequence state (after y/d/c + 's').
pub const SurroundPending = union(enum) {
    /// ds: waiting for the delimiter char to delete
    delete,
    /// cs: waiting for the old delimiter char
    change_old,
    /// cs: old char seen, waiting for the new delimiter char
    change_new: u8,
    /// ys: waiting for the motion (or 'i'/'a' text object)
    add_motion,
    /// ys: motion seen, waiting for the wrapper char
    add_char: struct {
        motion: Motion.Motion,
        args: Motion.Args,
        count: u32,
        exclusive_end: bool,
        text_object: ?TextObject.Kind = null,
    },
};

/// ga sequence state.
pub const AlignPending = union(enum) {
    /// ga in normal mode: waiting for the motion (or 'i'/'a' text object)
    motion,
    /// motion seen: waiting for the delimiter char
    char: struct {
        motion: Motion.Motion,
        args: Motion.Args,
        count: u32,
        text_object: ?TextObject.Kind = null,
    },
    /// ga in visual mode: the selection is the range, waiting for the char
    visual_char,
};

const max_count_digits = 9; // count saturates at 999_999_999 (fits u32)

pub const State = struct {
    mode: Mode = .normal,
    count_digits: []const u8 = "", // pending count prefix (unparsed)
    pending_op: ?KeyEvent.ActionId = null, // d / c / y seen, awaiting motion
    operator_count: u32 = 1, // prefix captured before d/c/y; digits now belong to the motion
    motion_args: Motion.Args = .{}, // last find/till char for ';'/',' repeat
    /// last executed action for '.' repeat
    last_action: ?KeyEvent.ActionId = null,
    last_count: u32 = 1,
    /// Full snapshot of the last repeatable edit ('.' replays it). Covers
    /// what last_action cannot: operator + motion / text object combos.
    last_repeat: ?Repeat = null,
    /// insert-mode key before current (for jk detection)
    prev_insert_key: ?vaxis.Key = null,

    // ---- internal sequence state (extended beyond the skeleton) ----
    /// 'g' seen, awaiting the second key (gg → first_line, ge → word_prev_end)
    pending_g: bool = false,
    /// 'z' seen, awaiting the second key (zz/zt/zb scroll; the fold family
    /// za/zo/zc/… extends this same prefix state).
    pending_z: bool = false,
    /// '[' or ']' seen (diagnostic navigation prefix), awaiting 'd'.
    pending_bracket: ?u8 = null,
    /// f/F/t/T seen, awaiting the target char (stores the find action)
    pending_find: ?KeyEvent.ActionId = null,
    /// q/@ seen, awaiting the register char a-z (stores .record_macro /
    /// .play_macro; like pending_find it holds the arming action)
    pending_macro: ?KeyEvent.ActionId = null,
    /// operator + 'i'/'a' seen (text-object inner/around), awaiting the target
    /// char (w ( ) [ { < ' " `); stores 'i' or 'a'
    pending_text_object: ?u8 = null,
    /// leader (Space) seen, awaiting the next key (<leader>f etc.)
    pending_leader: bool = false,
    /// <leader>s seen (picker family), awaiting f/t/b/r/p/k/d
    pending_leader_s: bool = false,
    /// <leader>b seen (buffer family), awaiting b/n/j/k
    pending_leader_b: bool = false,
    pending_leader_r: bool = false,
    pending_leader_l: bool = false,
    pending_leader_t: bool = false,
    /// <leader>g seen (git hunk family, M3a), awaiting s/r/p
    pending_leader_git: bool = false,
    /// <leader> tab seen (workspace family, M5), awaiting n/./r/d/x/[ /]
    pending_leader_tab: bool = false,
    /// surround sequence (ys/ds/cs) in progress
    pending_surround: ?SurroundPending = null,
    /// 'g' + 'c' seen (comment sequence), awaiting 'c' (line) — gc in visual
    /// mode is handled by the caller
    pending_gc: bool = false,
    /// ga sequence in progress (motion/text object, then the delimiter char)
    pending_align: ?AlignPending = null,

    /// backing storage for count_digits. The slice points into this buffer,
    /// so State must not be copied by value while a count is pending.
    count_buf: [max_count_digits]u8 = undefined,
    count_len: u8 = 0,

    pub fn init() State {
        return .{};
    }

    /// Commit an operator to '.' after its motion produced an edit.
    pub fn rememberOperator(self: *State, command: OpMotion) void {
        if (command.op == .yank) return;
        self.last_action = command.op;
        self.last_count = command.count;
        self.last_repeat = .{ .op = command };
    }
};

/// Feed one key into the state machine. `keymap` is the keymap for the
/// *current* mode (Mode.zig does not choose it; the caller does).
pub fn handle(
    state: *State,
    key: vaxis.Key,
    keymap: KeyEvent.KeyMap,
) Result {
    return switch (state.mode) {
        .normal => handleNormal(state, key, keymap),
        .insert => handleInsert(state, key, keymap),
        .visual_char, .visual_line, .visual_block => handleVisual(state, key, keymap),
        .command => handleCommand(state, key, keymap),
    };
}

fn handleNormal(state: *State, key: vaxis.Key, keymap: KeyEvent.KeyMap) Result {
    // 0) operator + text object (diw / ci( / yaw …): 'i'/'a' seen, awaiting
    //    the target character. Runs before the surround branch: ysiw reuses
    //    this state with pending_surround == .add_motion.
    if (state.pending_text_object) |inner| {
        state.pending_text_object = null;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        const kind = blk: {
            if (key.codepoint > 0xFF) break :blk null;
            break :blk textObjectKind(inner, @intCast(key.codepoint));
        } orelse {
            resetPending(state);
            return .pending;
        };
        // ysiw etc.: the text object feeds a surround add
        if (state.pending_surround) |sp| {
            if (sp == .add_motion) {
                state.pending_surround = .{
                    .add_char = .{
                        .motion = .left, // unused with text_object
                        .args = .{},
                        .count = takeCount(state),
                        .exclusive_end = true,
                        .text_object = kind,
                    },
                };
                return .pending;
            }
            resetPending(state);
            return .pending;
        }
        // gaiw etc.: the text object feeds an align
        if (state.pending_align) |pa| {
            if (pa == .motion) {
                state.pending_align = .{
                    .char = .{
                        .motion = .left, // unused with text_object
                        .args = .{},
                        .count = 1,
                        .text_object = kind,
                    },
                };
                return .pending;
            }
            resetPending(state);
            return .pending;
        }
        if (state.pending_op) |op| {
            return emitOperator(state, .{
                .op = op,
                .motion = .left, // unused with a text object
                .args = .{},
                .count = takeCount(state),
                .exclusive_end = true,
                .text_object = kind,
            });
        }
        return .pending;
    }

    // 0c) surround sequence (ys/ds/cs) in progress — consumes keys.
    if (state.pending_surround != null) {
        return handleSurround(state, key, keymap);
    }

    // 0d) align sequence (ga): motion/text object then the delimiter char
    if (state.pending_align != null) {
        return handleAlign(state, key, keymap);
    }

    // 0a2) <leader>s pending (picker family)
    if (state.pending_leader_s) {
        state.pending_leader_s = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        switch (key.codepoint) {
            'f' => return emitAction(state, .picker_file), // <leader>sf files
            't' => return emitAction(state, .picker_grep), // <leader>st grep
            'b' => return emitAction(state, .picker_buffers), // <leader>sb buffers
            'r' => return emitAction(state, .picker_recent), // <leader>sr recent files
            'd' => return emitAction(state, .diagnostics_list), // <leader>sd diagnostics
            'k' => return emitAction(state, .picker_keymaps), // <leader>sk keymap search
            'p' => return emitAction(state, .picker_themes), // <leader>sp theme picker
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    // 0a3) <leader>r pending: rn — LSP rename symbol
    if (state.pending_leader_r) {
        state.pending_leader_r = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        switch (key.codepoint) {
            'n' => return emitAction(state, .rename_symbol), // <leader>rn rename
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    // 0a3) <leader>l pending: lf — LSP format document, lg — lazygit.
    if (state.pending_leader_l) {
        state.pending_leader_l = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        switch (key.codepoint) {
            'f' => return emitAction(state, .format_document), // <leader>lf format
            'g' => return emitAction(state, .git_lazygit), // <leader>lg lazygit
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    // 0a3) <leader>g pending (git hunk family, M3a): gs — stage, gr — reset,
    //     gp — preview.
    if (state.pending_leader_git) {
        state.pending_leader_git = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        switch (key.codepoint) {
            's' => return emitAction(state, .hunk_stage), // <leader>gs stage
            'r' => return emitAction(state, .hunk_reset), // <leader>gr reset
            'v' => return emitAction(state, .git_review),
            'p' => return emitAction(state, .hunk_preview), // <leader>gp preview
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    // 0a3) <leader>t pending: ti — LSP inlay hints, tb — git blame toggle.
    if (state.pending_leader_t) {
        state.pending_leader_t = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        switch (key.codepoint) {
            'i' => return emitAction(state, .inlay_hints), // <leader>ti inlay hints
            'b' => return emitAction(state, .blame_toggle), // <leader>tb blame
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    // 0a3) <leader> tab pending (workspace family): n new / . pick / r rename /
    //      d delete / x kill session / [ prev / ] next.
    if (state.pending_leader_tab) {
        state.pending_leader_tab = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        switch (key.codepoint) {
            'n' => return emitAction(state, .workspace_new),
            '.' => return emitAction(state, .workspace_pick),
            'r' => return emitAction(state, .workspace_rename),
            'd' => return emitAction(state, .workspace_delete),
            'x' => return emitAction(state, .workspace_kill_session),
            '[' => return emitAction(state, .workspace_prev),
            ']' => return emitAction(state, .workspace_next),
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    // 0a3) <leader>b pending (buffer family): bb prev / bn next / bj pick /
    //     bk close / bh move to left window / bl move to right window.
    if (state.pending_leader_b) {
        state.pending_leader_b = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        switch (key.codepoint) {
            'b' => return emitAction(state, .prev_buffer), // <leader>bb prev
            'n' => return emitAction(state, .next_buffer), // <leader>bn next
            'j' => return emitAction(state, .picker_buffers), // <leader>bj pick
            'k' => return emitAction(state, .close_buffer), // <leader>bk close
            'h' => return emitAction(state, .buffer_to_left_win), // <leader>bh move to left window
            'l' => return emitAction(state, .buffer_to_right_win), // <leader>bl move to right window
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    // 0a4) ] or [ pending (diagnostic navigation prefix): awaiting d —
    //     ]d/[d; 'c' — ]c/[c git hunk navigation (M3a).
    if (state.pending_bracket) |b| {
        state.pending_bracket = null;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        if (key.codepoint == 'd' and !key.mods.ctrl and !key.mods.alt) {
            return emitAction(state, if (b == ']') .diagnostic_next else .diagnostic_prev);
        }
        if (key.codepoint == 'c' and !key.mods.ctrl and !key.mods.alt) {
            return emitAction(state, if (b == ']') .hunk_next else .hunk_prev);
        }
        return .pending;
    }

    // 0a5) 'z' prefix pending: zz/zt/zb scroll the view. Extensible — the
    // fold family (za/zo/zc/zR/…) plugs in here without touching the keymap
    // table ('z' itself is deliberately unbound there, like 'g').
    if (state.pending_z) {
        state.pending_z = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        if (!isPlain(key)) {
            resetPending(state);
            return .pending;
        }
        switch (key.codepoint) {
            'z' => return emitAction(state, .scroll_cursor_center), // zz
            't' => return emitAction(state, .scroll_cursor_top), // zt
            'b' => return emitAction(state, .scroll_cursor_bottom), // zb
            // fold family (view/buffer state, not edits — excluded from '.')
            'a' => return emitAction(state, .fold_toggle), // za
            'o' => return emitAction(state, .fold_open), // zo
            'c' => return emitAction(state, .fold_close), // zc
            'R' => return emitAction(state, .fold_open_all), // zR
            'M' => return emitAction(state, .fold_close_all), // zM
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    // 0b) leader (Space) pending — next key picks the <leader> action.
    if (state.pending_leader) {
        state.pending_leader = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        switch (key.codepoint) {
            vaxis.Key.tab => {
                state.pending_leader_tab = true;
                return .pending;
            },
            'f' => return emitAction(state, .leader_find), // <leader>f easymotion
            'e' => return emitAction(state, .filetree_toggle), // <leader>e tree
            'E' => return emitAction(state, .filetree_locate), // <leader>E locate
            's' => {
                state.pending_leader_s = true;
                return .pending;
            },
            'b' => {
                state.pending_leader_b = true;
                return .pending;
            },
            'r' => {
                state.pending_leader_r = true;
                return .pending;
            },
            'l' => {
                state.pending_leader_l = true;
                return .pending;
            },
            't' => {
                state.pending_leader_t = true;
                return .pending;
            },
            'o' => return emitAction(state, .document_outline), // <leader>o outline
            'a' => return emitAction(state, .ai_toggle), // <leader>a AI chat
            'i' => return emitAction(state, .inline_edit), // <leader>i inline edit
            'j' => return emitAction(state, .hint_mode), // <leader>j hint mode
            'h' => return emitAction(state, .search_clear), // immediate :noh
            'g' => {
                state.pending_leader_git = true; // <leader>g — git hunk family
                return .pending;
            },
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    // 0f) q/@ register char pending — the next plain key IS the register.
    if (state.pending_macro) |macro_action| {
        state.pending_macro = null;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        if (isPlain(key)) {
            // @@ replays the last played register (the caller resolves it)
            if (macro_action == .play_macro and key.codepoint == '@') {
                const count = takeCount(state);
                return .{ .macro = .{ .op = .play, .reg = '@', .count = count } };
            }
            if (key.codepoint >= 'a' and key.codepoint <= 'z') {
                const count = takeCount(state);
                return .{ .macro = .{
                    .op = if (macro_action == .record_macro) .record else .play,
                    .reg = @intCast(key.codepoint),
                    .count = count,
                } };
            }
        }
        // not a register name: the whole sequence is cancelled, like vim
        resetPending(state);
        return .pending;
    }

    // 1) f/F/t/T target char pending — the next key IS the target.
    if (state.pending_find) |find_action| {
        state.pending_find = null;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        var cp = if (key.mods.shift) key.shifted_codepoint orelse key.codepoint else key.codepoint;
        if (key.text) |text| cp = std.unicode.utf8Decode(text) catch cp;
        if (cp == 0 or cp > 0x10FFFF or
            (cp >= 0xD800 and cp <= 0xDFFF))
        {
            // Fuzzy terminals/IMEs may report UTF-8 only in `text`.
            const text = key.text orelse return .pending;
            cp = std.unicode.utf8Decode(text) catch return .pending;
        }
        if (cp == 0 or cp > 0x10FFFF or
            (cp >= 0xD800 and cp <= 0xDFFF)) return .pending;
        const motion = findMotion(find_action);
        const ch: u21 = @intCast(cp);
        state.motion_args.last = .{ .motion = motion, .ch = ch };
        return emitMotion(state, motion, .{ .ch = ch });
    }

    // 2) 'g' prefix pending (gg / ge / ...).
    // 'g' + 'c' seen (gcc comment toggle, gc visual handled by caller)
    if (state.pending_gc) {
        state.pending_gc = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        switch (key.codepoint) {
            'c' => return emitAction(state, .toggle_comment_line), // gcc
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    if (state.pending_g) {
        state.pending_g = false;
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        // g Ctrl+a / g Ctrl+x — number increment/decrement. In visual mode
        // they are the column operations (each line's first number ± its
        // 1-based line offset); in normal mode g Ctrl+a is plain Ctrl+a.
        if (key.codepoint == 'a' and key.mods.ctrl) {
            return if (isVisualMode(state))
                emitAction(state, .increment_visual)
            else
                emitAction(state, .increment);
        }
        if (key.codepoint == 'x' and key.mods.ctrl) {
            return if (isVisualMode(state))
                emitAction(state, .decrement_visual)
            else
                emitAction(state, .decrement);
        }
        switch (key.codepoint) {
            'g' => return emitMotion(state, .first_line, .{}),
            // ge / gE = end of previous word / WORD
            'e' => return emitMotion(state, .word_prev_end, .{}),
            'E' => return emitMotion(state, .word_prev_end_big, .{}),
            // gt / gT — next / previous buffer
            't' => return emitAction(state, .next_buffer),
            'T' => return emitAction(state, .prev_buffer),
            // gcc / gc — comment sequences
            'c' => {
                state.pending_gc = true;
                return .pending;
            },
            // gl — diagnostics for the cursor line (LSP)
            'l' => return emitAction(state, .diagnostic_line),
            // LSP semantic navigation: gd / gD / gr / gI / gs
            'd' => return emitAction(state, .definition),
            'D' => return emitAction(state, .declaration),
            'r' => return emitAction(state, .references),
            'I' => return emitAction(state, .implementation),
            's' => return emitAction(state, .signature_help),
            // ga — align lines by a delimiter
            'a' => {
                state.pending_align = if (state.mode == .visual_char or
                    state.mode == .visual_line or state.mode == .visual_block)
                    .visual_char
                else
                    .motion;
                return .pending;
            },
            else => {
                resetPending(state);
                return .pending;
            },
        }
    }

    // 3) count digits. A bare '0' (nothing accumulated yet) is the
    //    line_start_bol motion, never the start of a count.
    if (isPlain(key) and key.codepoint >= '0' and key.codepoint <= '9') {
        if (state.count_len == 0 and key.codepoint == '0') {
            return emitMotion(state, .line_start_bol, .{});
        }
        pushCountDigit(state, @intCast(key.codepoint));
        return .pending;
    }

    // 4) operator pending — awaiting a motion (or same-op repeat → linewise).
    if (state.pending_op) |op| {
        if (isEscape(key)) {
            resetPending(state);
            return .pending;
        }
        // 'i'/'a' after an operator start a text object (diw, ci(, yaw…)
        if (key.codepoint == 'i' or key.codepoint == 'a') {
            state.pending_text_object = @intCast(key.codepoint);
            return .pending;
        }
        // 's' after y/d/c starts a surround sequence (ys / ds / cs)
        if (key.codepoint == 's' and (op == .yank or op == .delete or op == .change)) {
            state.pending_op = null;
            if (op != .yank) resetCount(state); // only ys takes a counted motion
            state.pending_surround = switch (op) {
                .yank => .add_motion,
                .delete => .delete,
                .change => .change_old,
                else => unreachable,
            };
            return .pending;
        }
        if (KeyEvent.lookup(keymap, key)) |action| {
            if (action == op) { // dd / cc / yy → whole-line operation
                return emitOperator(state, .{
                    .op = op,
                    .motion = .line_start, // linewise sentinel, see Result docs
                    .args = .{},
                    .count = takeCount(state),
                    .exclusive_end = false,
                });
            }
            switch (action) {
                .find_char, .find_char_back, .till_char, .till_char_back => {
                    state.pending_find = action; // dfx: keep the op pending
                    return .pending;
                },
                else => {},
            }
            if (actionToMotion(action)) |m| {
                return emitMotion(state, m, .{});
            }
            // H/M/L are viewport motions: not in actionToMotion (that table
            // is shared with ga/ys motion capture, whose callers can't
            // resolve viewport targets), but operators DO take them (dH…).
            if (viewMotionOf(action)) |m| {
                return emitMotion(state, m, .{});
            }
        }
        if (key.codepoint == 'g') { // dgg / dge
            state.pending_g = true;
            return .pending;
        }
        // M0: anything else cancels the pending operator.
        resetPending(state);
        return .pending;
    }

    // 5) 'g' prefix (gg / ge / ...) — handled as a sequence, not via the
    //    keymap (the table binds 'g' to .noop).
    if (key.codepoint == 'g') {
        state.pending_g = true;
        return .pending;
    }

    // 5a) 'z' prefix (zz/zt/zb; folds like za extend it later) — same
    //     sequence pattern as 'g'; 'z' is unbound in the keymap table.
    if (isPlain(key) and key.codepoint == 'z') {
        state.pending_z = true;
        return .pending;
    }

    // 6) plain keymap lookup.
    const action = KeyEvent.lookup(keymap, key) orelse {
        // Unbound ']' / '[' start the diagnostic-navigation prefix. Arming it
        // here — after every pending-sequence handler — keeps ']'/'[' usable
        // as find targets (f]) and lets an invalid key cancel a pending
        // operator (d]) like vim.
        if (isPlain(key) and (key.codepoint == ']' or key.codepoint == '[')) {
            state.pending_bracket = @intCast(key.codepoint);
        }
        return .pending;
    };
    return dispatchNormal(state, action);
}

fn dispatchNormal(state: *State, action: KeyEvent.ActionId) Result {
    return switch (action) {
        // movements → motions
        .move_left => emitMotion(state, .left, .{}),
        .move_down => emitMotion(state, .down, .{}),
        .move_up => emitMotion(state, .up, .{}),
        .move_right => emitMotion(state, .right, .{}),
        .word_next => emitMotion(state, .word_next, .{}),
        .word_next_end => emitMotion(state, .word_next_end, .{}),
        .word_prev => emitMotion(state, .word_prev, .{}),
        .word_next_big => emitMotion(state, .word_next_big, .{}),
        .word_next_end_big => emitMotion(state, .word_next_end_big, .{}),
        .word_prev_big => emitMotion(state, .word_prev_big, .{}),
        .word_prev_end_big => emitMotion(state, .word_prev_end_big, .{}),
        // ActionId.word_prev_end exists but no keymap key produces it in M0
        // (ge is handled by the 'g' prefix) and Motion has no such member.
        .word_prev_end => .pending,
        .line_start => emitMotion(state, .line_start, .{}),
        .line_start_bol => emitMotion(state, .line_start_bol, .{}),
        .line_end => emitMotion(state, .line_end, .{}),
        .goto_first_line => emitMotion(state, .first_line, .{}),
        .goto_last_line => emitMotion(state, .last_line, .{}),
        // H/M/L — viewport motions; main.zig resolves the target line from
        // the focused window (the motion layer doesn't know the viewport).
        .goto_view_top => emitMotion(state, .view_top_line, .{}),
        .goto_view_middle => emitMotion(state, .view_middle_line, .{}),
        .goto_view_bottom => emitMotion(state, .view_bottom_line, .{}),
        // zz/zt/zb arrive here only from the pending_z handler (they are
        // actions, not motions — the cursor doesn't move)
        .scroll_cursor_center, .scroll_cursor_top, .scroll_cursor_bottom => emitAction(state, action),
        .paragraph_prev => emitMotion(state, .paragraph_prev, .{}),
        .paragraph_next => emitMotion(state, .paragraph_next, .{}),
        .match_pair => emitMotion(state, .match_pair, .{}),
        .page_up => emitMotion(state, .page_up, .{}),
        .page_down => emitMotion(state, .page_down, .{}),
        .half_page_up => emitMotion(state, .half_page_up, .{}),
        .half_page_down => emitMotion(state, .half_page_down, .{}),
        // find/till → wait for the target char
        .find_char, .find_char_back, .till_char, .till_char_back => blk: {
            state.pending_find = action;
            break :blk .pending;
        },
        // ';'/',' repeat the last find/till (reversed for ',')
        .repeat_find => if (state.motion_args.last) |last|
            emitMotion(state, last.motion, .{ .ch = last.ch })
        else
            .pending,
        .repeat_find_back => if (state.motion_args.last) |last|
            emitMotion(state, reverseFind(last.motion), .{ .ch = last.ch })
        else
            .pending,
        .yank_to_eol => blk: {
            if (state.mode != .normal) break :blk .pending;
            state.pending_op = .yank;
            break :blk emitMotion(state, .line_end, .{});
        },
        // operators → pending until a motion arrives
        .delete, .change, .yank => blk: {
            state.operator_count = takeCount(state);
            state.pending_op = action;
            break :blk .pending;
        },
        // mode entries. vim: a non-motion key cancels a pending operator —
        // 'd' then 'i' (or o/a/v/V/Ctrl+v) must NOT leave .delete armed, or
        // the first motion after returning to normal would silently delete.
        .insert_mode, .insert_before, .insert_line_after, .insert_line_before, .append, .append_end => blk: {
            state.pending_op = null;
            state.mode = .insert;
            state.prev_insert_key = null;
            break :blk emitAction(state, action);
        },
        .visual_char => blk: {
            state.pending_op = null;
            state.mode = .visual_char;
            break :blk emitAction(state, action);
        },
        .visual_line => blk: {
            state.pending_op = null;
            state.mode = .visual_line;
            break :blk emitAction(state, action);
        },
        .visual_block => blk: {
            state.pending_op = null;
            state.mode = .visual_block;
            break :blk emitAction(state, action);
        },
        .flip_visual => emitAction(state, .flip_visual),
        .enter_command_mode => blk: {
            resetPending(state);
            state.mode = .command;
            break :blk .command_mode;
        },
        .search_forward => blk: {
            resetPending(state);
            state.mode = .command;
            break :blk Result{ .search_mode = .forward };
        },
        .search_backward => blk: {
            resetPending(state);
            state.mode = .command;
            break :blk Result{ .search_mode = .backward };
        },
        .search_next, .search_prev, .search_clear => emitAction(state, action),
        // Esc with nothing pending: swallow
        .normal_mode => blk: {
            resetPending(state);
            break :blk .pending;
        },
        .undo => emitAction(state, .undo),
        .redo => emitAction(state, .redo),
        .repeat_last => emitAction(state, .repeat_last),
        .paste => emitAction(state, .paste),
        .paste_before => emitAction(state, .paste_before),
        .delete_char => emitAction(state, .delete_char),
        .delete_char_before => emitAction(state, .delete_char_before),
        .delete_to_eol => emitAction(state, .delete_to_eol),
        .change_to_eol => emitAction(state, .change_to_eol),
        .change_line => emitAction(state, .change_line),
        .replace_char => emitAction(state, .replace_char),
        .toggle_case => emitAction(state, .toggle_case),
        .join_lines => emitAction(state, .join_lines),
        .indent_line => emitAction(state, .indent_line),
        .dedent_line => emitAction(state, .dedent_line),
        .easymotion => emitAction(state, .easymotion),
        .leader_find => emitAction(state, .leader_find),
        .toggle_comment_line => emitAction(state, .toggle_comment_line),
        .increment => emitAction(state, .increment),
        .decrement => emitAction(state, .decrement),
        .increment_visual => emitAction(state, .increment_visual),
        .decrement_visual => emitAction(state, .decrement_visual),
        .mc_add => emitAction(state, .mc_add),
        .picker_file => emitAction(state, .picker_file),
        .picker_grep => emitAction(state, .picker_grep),
        .picker_buffers => emitAction(state, .picker_buffers),
        .picker_recent => emitAction(state, .picker_recent),
        .picker_keymaps => emitAction(state, .picker_keymaps),
        .picker_themes => emitAction(state, .picker_themes),
        .close_buffer => emitAction(state, .close_buffer),
        .buffer_to_left_win => emitAction(state, .buffer_to_left_win),
        .buffer_to_right_win => emitAction(state, .buffer_to_right_win),
        .filetree_toggle => emitAction(state, .filetree_toggle),
        .diagnostic_next => emitAction(state, .diagnostic_next),
        .diagnostic_prev => emitAction(state, .diagnostic_prev),
        .diagnostic_line => emitAction(state, .diagnostic_line),
        .diagnostics_list => emitAction(state, .diagnostics_list),
        .hover => emitAction(state, .hover),
        .definition => emitAction(state, .definition),
        .declaration => emitAction(state, .declaration),
        .references => emitAction(state, .references),
        .implementation => emitAction(state, .implementation),
        .signature_help => emitAction(state, .signature_help),
        .rename_symbol => emitAction(state, .rename_symbol),
        .format_document => emitAction(state, .format_document),
        .inlay_hints => emitAction(state, .inlay_hints),
        .document_outline => emitAction(state, .document_outline),
        .filetree_locate => emitAction(state, .filetree_locate),
        .hunk_next => emitAction(state, .hunk_next),
        .hunk_prev => emitAction(state, .hunk_prev),
        .hunk_stage => emitAction(state, .hunk_stage),
        .hunk_reset => emitAction(state, .hunk_reset),
        .hunk_preview => emitAction(state, .hunk_preview),
        .blame_toggle => emitAction(state, .blame_toggle),
        .git_review => emitAction(state, .git_review),
        .git_lazygit => emitAction(state, .git_lazygit),
        .term_float => emitAction(state, .term_float),
        .term_bottom => emitAction(state, .term_bottom),
        .term_right => emitAction(state, .term_right),
        .ai_toggle => emitAction(state, .ai_toggle),
        .inline_edit => emitAction(state, .inline_edit),
        .next_buffer => emitAction(state, .next_buffer),
        .prev_buffer => emitAction(state, .prev_buffer),
        .leader => blk: {
            state.pending_leader = true;
            break :blk .pending;
        },
        // q / @ arm the register-char sequence. Recording is a normal-mode
        // command only (vim has no visual q); @ IS allowed in visual mode —
        // the caller replays the register once per selected line (vim
        // :'<,'>normal! @{reg} semantics).
        .record_macro => blk: {
            if (state.mode != .normal) break :blk .pending;
            state.pending_macro = action;
            break :blk .pending;
        },
        .play_macro => blk: {
            state.pending_macro = action;
            break :blk .pending;
        },
        // never produced by the keymap tables (the fold actions come from
        // the pending_z handler and the workspace actions from the
        // pending_leader_tab handler, never through dispatchNormal)
        .insert_char, .insert_exit, .fold_toggle, .fold_open, .fold_close, .fold_open_all, .fold_close_all, .hint_mode, .workspace_new, .workspace_pick, .workspace_rename, .workspace_delete, .workspace_kill_session, .workspace_prev, .workspace_next, .noop => .pending,
    };
}

fn handleInsert(state: *State, key: vaxis.Key, keymap: KeyEvent.KeyMap) Result {
    // Esc / Ctrl-c (via the insert keymap) → back to normal.
    if (KeyEvent.lookup(keymap, key)) |action| {
        if (action == .normal_mode) {
            state.mode = .normal;
            state.prev_insert_key = null;
            return .to_normal;
        }
    }
    // 'j' followed by plain 'k' exits to normal; that 'k' must NOT be
    // inserted (the caller inserts only `.action` results whose action is
    // `.insert_char`).
    if (isPlain(key)) {
        if (key.codepoint == 'k' and state.prev_insert_key != null and
            state.prev_insert_key.?.codepoint == 'j')
        {
            state.mode = .normal;
            state.prev_insert_key = null;
            return .to_normal;
        }
        state.prev_insert_key = key;
    } else {
        state.prev_insert_key = null; // modified keys break the jk chain
    }
    return emitAction(state, .insert_char);
}

fn handleVisual(state: *State, key: vaxis.Key, keymap: KeyEvent.KeyMap) Result {
    // Esc / Ctrl-c → back to normal.
    if (isEscape(key) or isCtrlC(key)) {
        state.mode = .normal;
        resetPending(state);
        return .to_normal;
    }
    // A pending char-consuming sequence (f/F/t/T target, q/@ register)
    // takes the next key RAW — delegate before the visual shortcuts below
    // swallow it (visual @y/@d/@c/@o must not read as yank/delete/flip;
    // same for find targets like fd).
    if (state.pending_find != null or state.pending_macro != null) {
        return handleNormal(state, key, keymap);
    }
    // A pending 'g' prefix outranks the direct visual d/c/y shortcuts below:
    // vim's visual `gc` toggles comments in TWO keys (`g`, `c`), while a bare
    // `c` still changes the selection. Normal `gcc` remains a three-key
    // sequence (handleNormal: pending_g -> pending_gc -> c).
    if (state.pending_g or state.pending_gc) {
        if (isPlain(key) and key.codepoint == 'c') {
            resetPending(state);
            return emitAction(state, .toggle_comment_line);
        }
        // Any other g-prefixed key (gg/ge/gd/...) is parsed by the sequence
        // handler; the direct shortcuts only apply without a prefix.
        return handleNormal(state, key, keymap);
    }
    // visual 'o': flip the selection (swap anchor and cursor)
    if (isPlain(key) and key.codepoint == 'o') {
        return emitAction(state, .flip_visual);
    }
    // d/c/y act directly on the selection (vim: no motion needed after them)
    if (state.pending_op == null) {
        if (KeyEvent.lookup(keymap, key)) |action| {
            if (action == .delete_char) return emitAction(state, .delete);
            if (action == .delete or action == .change or action == .yank) {
                return emitAction(state, action);
            }
        }
    }
    // otherwise visual shares the normal-mode parser (motions, operators…)
    return handleNormal(state, key, keymap);
}

fn handleCommand(state: *State, key: vaxis.Key, keymap: KeyEvent.KeyMap) Result {
    _ = keymap;
    // M0: the command-line widget owns input after ':'; we only exit.
    if (isEscape(key) or isCtrlC(key)) {
        state.mode = .normal;
        return .to_normal;
    }
    return .pending;
}

// ---- helpers ----

fn emitMotion(state: *State, motion: Motion.Motion, args: Motion.Args) Result {
    const count = takeCount(state);
    const exclusive_end = !isLinewise(motion);
    const inclusive = isInclusive(motion);
    if (state.pending_op) |op| {
        return emitOperator(state, .{
            .op = op,
            .motion = motion,
            .args = args,
            .count = count,
            .exclusive_end = exclusive_end,
            .inclusive = inclusive,
        });
    }
    return .{ .motion = .{
        .motion = motion,
        .args = args,
        .count = count,
        .exclusive_end = exclusive_end,
        .inclusive = inclusive,
    } };
}

/// vim motions whose operator range INCLUDES the character at the target
/// (d$ keeps the last char, de keeps the word end, dfx keeps x, dt_ keeps
/// the char before _, d% keeps the matching bracket). All others are
/// naturally exclusive (half-open; backward T is exclusive too).
fn isInclusive(motion: Motion.Motion) bool {
    return switch (motion) {
        .word_next_end, // e
        .word_prev_end, // ge
        .word_next_end_big, // E
        .word_prev_end_big, // gE
        .line_end, // $
        .find, // f
        .find_back, // F
        .till, // t (the landing character IS the last deleted/yanked byte;
        //        dt_ on "stdout_buffer" leaves "std_buffer"). Backward T
        //        stays exclusive: dT_ on "abc_def" leaves "abc_f".
        .match_pair, // %
        => true,
        else => false,
    };
}

fn emitOperator(state: *State, command: OpMotion) Result {
    state.pending_op = null;
    return .{ .op_motion = command };
}

/// Map a text-object target character (after 'i' or 'a') to a Kind.
fn textObjectKind(inner: u8, ch: u8) ?TextObject.Kind {
    const around = inner == 'a';
    return switch (ch) {
        'w' => if (around) .around_word else .inner_word,
        '(', ')' => if (around) .around_paren else .inner_paren,
        '[', ']' => if (around) .around_bracket else .inner_bracket,
        '{', '}' => if (around) .around_brace else .inner_brace,
        '<', '>' => if (around) .around_angle else .inner_angle,
        '\'' => if (around) .around_quote else .inner_quote,
        '"' => if (around) .around_dquote else .inner_dquote,
        '`' => if (around) .around_tick else .inner_tick,
        else => null,
    };
}

fn emitAction(state: *State, action: KeyEvent.ActionId) Result {
    const count = takeCount(state);
    // Only top-level edits replace the dot snapshot. In particular, entering
    // Visual mode and yanking a selection must preserve the previous change.
    switch (action) {
        .insert_mode,
        .insert_before,
        .insert_line_after,
        .insert_line_before,
        .append,
        .append_end,
        .delete,
        .change,
        .delete_char,
        .delete_char_before,
        .delete_to_eol,
        .change_to_eol,
        .change_line,
        .replace_char,
        .toggle_case,
        .join_lines,
        .indent_line,
        .dedent_line,
        .paste,
        .paste_before,
        .toggle_comment_line,
        .increment,
        .decrement,
        .increment_visual,
        .decrement_visual,
        => {
            state.last_action = action;
            state.last_count = count;
            state.last_repeat = .{ .action = .{ .action = action, .count = count } };
        },
        else => {},
    }
    return .{ .action = .{ .action = action, .count = count } };
}

/// Character-wise motions exclude the end char for operators (vim 'exclusive'
/// motions); line-wise motions include whole lines.
fn isLinewise(motion: Motion.Motion) bool {
    return switch (motion) {
        .down, .up, .first_line, .last_line, .paragraph_prev, .paragraph_next, .page_up, .page_down, .half_page_up, .half_page_down => true,
        // H/M/L are linewise in vim (dH deletes whole lines up to the first
        // visible one)
        .view_top_line, .view_middle_line, .view_bottom_line => true,
        else => false,
    };
}

/// H/M/L action → viewport motion. Kept OUT of actionToMotion: that table is
/// shared with ga/ys motion capture, whose callers (execAlign/execSurround)
/// resolve ranges through Motion.target and can't handle viewport motions.
fn viewMotionOf(action: KeyEvent.ActionId) ?Motion.Motion {
    return switch (action) {
        .goto_view_top => .view_top_line,
        .goto_view_middle => .view_middle_line,
        .goto_view_bottom => .view_bottom_line,
        else => null,
    };
}

fn actionToMotion(action: KeyEvent.ActionId) ?Motion.Motion {
    return switch (action) {
        .move_left => .left,
        .move_down => .down,
        .move_up => .up,
        .move_right => .right,
        .word_next => .word_next,
        .word_next_end => .word_next_end,
        .word_prev => .word_prev,
        .word_next_big => .word_next_big,
        .word_next_end_big => .word_next_end_big,
        .word_prev_big => .word_prev_big,
        .line_start => .line_start,
        .line_start_bol => .line_start_bol,
        .line_end => .line_end,
        .goto_first_line => .first_line,
        .goto_last_line => .last_line,
        .paragraph_prev => .paragraph_prev,
        .paragraph_next => .paragraph_next,
        .match_pair => .match_pair,
        .page_up => .page_up,
        .page_down => .page_down,
        .half_page_up => .half_page_up,
        .half_page_down => .half_page_down,
        else => null,
    };
}

fn findMotion(action: KeyEvent.ActionId) Motion.Motion {
    return switch (action) {
        .find_char => .find,
        .find_char_back => .find_back,
        .till_char => .till,
        .till_char_back => .till_back,
        else => unreachable,
    };
}

fn reverseFind(motion: Motion.Motion) Motion.Motion {
    return switch (motion) {
        .find => .find_back,
        .find_back => .find,
        .till => .till_back,
        .till_back => .till,
        else => motion,
    };
}

fn isPlain(key: vaxis.Key) bool {
    return key.mods.eql(.{});
}

fn isVisualMode(state: *const State) bool {
    return switch (state.mode) {
        .visual_char, .visual_line, .visual_block => true,
        else => false,
    };
}

fn isEscape(key: vaxis.Key) bool {
    return key.codepoint == vaxis.Key.escape;
}

fn isCtrlC(key: vaxis.Key) bool {
    return key.codepoint == 'c' and key.mods.eql(.{ .ctrl = true });
}

fn pushCountDigit(state: *State, digit: u8) void {
    if (state.count_len >= max_count_digits) return; // saturate
    state.count_buf[state.count_len] = digit;
    state.count_len += 1;
    state.count_digits = state.count_buf[0..state.count_len];
}

fn resetCount(state: *State) void {
    state.count_len = 0;
    state.count_digits = "";
    state.operator_count = 1;
}

fn takeCount(state: *State) u32 {
    var v: u32 = 0;
    for (state.count_digits) |d| {
        v = v * 10 + (d - '0');
    }
    const count = @min(state.operator_count *| @max(v, 1), 999_999_999);
    resetCount(state);
    return count;
}
/// True while a `<leader>` sequence is awaiting its next key (including the
/// `s`/`b`/`r`/`l`/`t`/`g`/TAB sub-families). Key routers that run BEFORE the
/// mode state machine (the file tree) must let the sequence finish instead of
/// consuming its tail — otherwise `<leader>j` from the tree would move the
/// tree selection and leave a dangling leader prefix.
pub fn leaderPending(state: *const State) bool {
    return state.pending_leader or state.pending_leader_s or state.pending_leader_b or
        state.pending_leader_r or state.pending_leader_l or state.pending_leader_t or
        state.pending_leader_git or state.pending_leader_tab;
}

/// True when no count/operator/prefix sequence is pending — the next key
/// starts a fresh command. The macro-recording caller uses this to decide
/// whether a bare 'q' STOPS recording: vim only treats 'q' as stop when it
/// is a top-level normal-mode command; 'q' as a find target (fq), a motion
/// (dq), a count continuation, … is recorded like any other key.
pub fn idle(state: *const State) bool {
    return state.pending_op == null and !state.pending_g and !state.pending_z and
        state.pending_bracket == null and state.pending_find == null and
        state.pending_text_object == null and !state.pending_leader and
        !state.pending_leader_s and !state.pending_leader_b and
        !state.pending_leader_r and !state.pending_leader_l and
        !state.pending_leader_t and !state.pending_leader_git and
        !state.pending_leader_tab and state.pending_surround == null and
        !state.pending_gc and state.pending_align == null and
        state.pending_macro == null and state.count_len == 0;
}

fn resetPending(state: *State) void {
    state.pending_op = null;
    state.pending_g = false;
    state.pending_z = false;
    state.pending_find = null;
    state.pending_text_object = null;
    state.pending_leader = false;
    state.pending_leader_s = false;
    state.pending_leader_b = false;
    state.pending_leader_r = false;
    state.pending_leader_l = false;
    state.pending_leader_t = false;
    state.pending_leader_git = false;
    state.pending_leader_tab = false;
    state.pending_surround = null;
    state.pending_align = null;
    state.pending_bracket = null;
    state.pending_gc = false;
    state.pending_macro = null;
    resetCount(state);
}

// ---- align (ga) ----

fn handleAlign(state: *State, key: vaxis.Key, keymap: KeyEvent.KeyMap) Result {
    if (isEscape(key)) {
        resetPending(state);
        return .pending;
    }
    switch (state.pending_align.?) {
        .visual_char => {
            const ch = charOf(key) orelse {
                resetPending(state);
                return .pending;
            };
            state.pending_align = null;
            return .{ .align_lines = .{ .char = ch, .selection = true } };
        },
        .motion => {
            // 'i'/'a' → text object (gaiw, gai(…) — resolved by the text-object
            // branch which converts .motion into .char
            if (key.codepoint == 'i' or key.codepoint == 'a') {
                state.pending_text_object = @intCast(key.codepoint);
                return .pending;
            }
            if (KeyEvent.lookup(keymap, key)) |action| {
                if (actionToMotion(action)) |m| {
                    const count = takeCount(state);
                    state.pending_align = .{ .char = .{ .motion = m, .args = .{}, .count = count } };
                    return .pending;
                }
            }
            resetPending(state);
            return .pending;
        },
        .char => |saved| {
            const ch = charOf(key) orelse {
                resetPending(state);
                return .pending;
            };
            state.pending_align = null;
            return .{ .align_lines = .{
                .char = ch,
                .motion = saved.motion,
                .args = saved.args,
                .count = saved.count,
                .text_object = saved.text_object,
            } };
        },
    }
}

// ---- surround (ys / ds / cs) ----

fn charOf(key: vaxis.Key) ?u8 {
    return if (key.codepoint > 0 and key.codepoint <= 0xFF) @intCast(key.codepoint) else null;
}

fn handleSurround(state: *State, key: vaxis.Key, keymap: KeyEvent.KeyMap) Result {
    if (isEscape(key)) {
        resetPending(state);
        return .pending;
    }
    switch (state.pending_surround.?) {
        .delete => {
            const ch = charOf(key) orelse {
                resetPending(state);
                return .pending;
            };
            state.pending_surround = null;
            return .{ .surround = .{ .op = .delete, .ch = ch } };
        },
        .change_old => {
            const ch = charOf(key) orelse {
                resetPending(state);
                return .pending;
            };
            state.pending_surround = .{ .change_new = ch };
            return .pending;
        },
        .change_new => {
            const ch = charOf(key) orelse {
                resetPending(state);
                return .pending;
            };
            state.pending_surround = null;
            return .{ .surround = .{ .op = .change, .ch = ch } };
        },
        .add_motion => {
            // 'i'/'a' → text object (ysiw, ysa(…) — resolved by the text-object
            // branch which converts .add_motion into .add_char
            if (key.codepoint == 'i' or key.codepoint == 'a') {
                state.pending_text_object = @intCast(key.codepoint);
                return .pending;
            }
            if (KeyEvent.lookup(keymap, key)) |action| {
                if (actionToMotion(action)) |m| {
                    const count = takeCount(state);
                    state.pending_surround = .{ .add_char = .{
                        .motion = m,
                        .args = .{},
                        .count = count,
                        .exclusive_end = true,
                    } };
                    return .pending;
                }
            }
            resetPending(state);
            return .pending;
        },
        .add_char => |saved| {
            const ch = charOf(key) orelse {
                resetPending(state);
                return .pending;
            };
            state.pending_surround = null;
            return .{ .surround = .{
                .op = .add,
                .ch = ch,
                .motion = saved.motion,
                .args = saved.args,
                .count = saved.count,
                .exclusive_end = saved.exclusive_end,
                .text_object = saved.text_object,
            } };
        },
    }
}

// ---- tests (parser-level; no document / cursor involved) ----

const testing = std.testing;
const Keymaps = @import("keymaps.zig");

fn press(cp: u21) vaxis.Key {
    return .{ .codepoint = cp };
}

fn esc() vaxis.Key {
    return .{ .codepoint = vaxis.Key.escape };
}

fn tag(r: Result) std.meta.Tag(Result) {
    return std.meta.activeTag(r);
}

test "count prefix: 5j → motion down with count 5" {
    var s = State.init();
    try testing.expectEqual(.pending, tag(handle(&s, press('5'), Keymaps.normal)));
    const r = handle(&s, press('j'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r));
    try testing.expectEqual(Motion.Motion.down, r.motion.motion);
    try testing.expectEqual(@as(u32, 5), r.motion.count);
}

test "count: 10 is count ten, not 0+1" {
    var s = State.init();
    _ = handle(&s, press('1'), Keymaps.normal);
    _ = handle(&s, press('0'), Keymaps.normal);
    try testing.expectEqualStrings("10", s.count_digits);
    const r = handle(&s, press('j'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r));
    try testing.expectEqual(@as(u32, 10), r.motion.count);
}

test "bare 0 → line_start_bol motion" {
    var s = State.init();
    const r = handle(&s, press('0'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r));
    try testing.expectEqual(Motion.Motion.line_start_bol, r.motion.motion);
}

test "3dw → op_motion(delete, word_next, count 3)" {
    var s = State.init();
    _ = handle(&s, press('3'), Keymaps.normal);
    _ = handle(&s, press('d'), Keymaps.normal);
    const r = handle(&s, press('w'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.delete, r.op_motion.op);
    try testing.expectEqual(Motion.Motion.word_next, r.op_motion.motion);
    try testing.expectEqual(@as(u32, 3), r.op_motion.count);
    try testing.expect(r.op_motion.exclusive_end); // charwise
}

test "operator parsing: multiply separate counts, including find, zero and text objects" {
    const cases = [_]struct { keys: []const u8, count: u32 }{
        .{ .keys = "2d3d", .count = 6 },
        .{ .keys = "2d3w", .count = 6 },
        .{ .keys = "12c10w", .count = 120 },
        .{ .keys = "2y3iw", .count = 6 },
        .{ .keys = "2d3fx", .count = 6 },
        .{ .keys = "2d0", .count = 2 },
        .{ .keys = "999999999d999999999d", .count = 999_999_999 },
    };
    for (cases) |case| {
        var s = State.init();
        var r: Result = .pending;
        for (case.keys) |key| r = handle(&s, press(key), Keymaps.normal);
        try testing.expectEqual(.op_motion, tag(r));
        try testing.expectEqual(case.count, r.op_motion.count);
        if (std.mem.endsWith(u8, case.keys, "0"))
            try testing.expectEqual(Motion.Motion.line_start_bol, r.op_motion.motion);
        try testing.expectEqual(@as(?Repeat, null), s.last_repeat);
        try testing.expectEqual(@as(u32, 1), handle(&s, press('j'), Keymaps.normal).motion.count);
    }
    var cancelled = State.init();
    for ("12d3") |key| _ = handle(&cancelled, press(key), Keymaps.normal);
    _ = handle(&cancelled, esc(), Keymaps.normal);
    try testing.expectEqual(@as(u32, 1), handle(&cancelled, press('j'), Keymaps.normal).motion.count);
}

test "operator parsing: yanks preserve the previous repeat in normal and visual modes" {
    for ([_][]const u8{ "yy", "yw", "y2iw", "vly", "Vjy" }) |keys| {
        var s = State.init();
        for ("2d") |key| _ = handle(&s, press(key), Keymaps.normal);
        s.rememberOperator(handle(&s, press('d'), Keymaps.normal).op_motion);
        const previous = s.last_repeat.?;
        var result: Result = .pending;
        for (keys) |key| result = handle(&s, press(key), Keymaps.normal);
        const op = switch (result) {
            .op_motion => |m| blk: {
                s.rememberOperator(m);
                break :blk m.op;
            },
            .action => |a| a.action,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(KeyEvent.ActionId.yank, op);
        try testing.expectEqualDeep(previous, s.last_repeat.?);
    }

    var s = State.init();
    for ("2d") |key| _ = handle(&s, press(key), Keymaps.normal);
    s.rememberOperator(handle(&s, press('d'), Keymaps.normal).op_motion);
    const previous = s.last_repeat.?;
    // Searching, inspecting the symbol and clearing highlights also leave
    // the editing command available, even across several read-only actions.
    for ("nK h") |key| _ = handle(&s, press(key), Keymaps.normal);
    try testing.expectEqualDeep(previous, s.last_repeat.?);
}

test "dd/yy → line-wise op_motion" {
    var s = State.init();
    _ = handle(&s, press('d'), Keymaps.normal);
    const r = handle(&s, press('d'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.delete, r.op_motion.op);
    try testing.expect(!r.op_motion.exclusive_end); // whole-line

    var s2 = State.init();
    _ = handle(&s2, press('y'), Keymaps.normal);
    const r2 = handle(&s2, press('y'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r2));
    try testing.expectEqual(KeyEvent.ActionId.yank, r2.op_motion.op);
    try testing.expect(!r2.op_motion.exclusive_end);
}

test "H/M/L → viewport motions; dH → linewise op_motion" {
    var s = State.init();
    try testing.expectEqual(Motion.Motion.view_top_line, handle(&s, press('H'), Keymaps.normal).motion.motion);
    try testing.expectEqual(Motion.Motion.view_middle_line, handle(&s, press('M'), Keymaps.normal).motion.motion);
    try testing.expectEqual(Motion.Motion.view_bottom_line, handle(&s, press('L'), Keymaps.normal).motion.motion);

    var s2 = State.init();
    _ = handle(&s2, press('d'), Keymaps.normal);
    const r = handle(&s2, press('H'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.delete, r.op_motion.op);
    try testing.expectEqual(Motion.Motion.view_top_line, r.op_motion.motion);
    try testing.expect(!r.op_motion.exclusive_end); // linewise, like vim dH
}

test "z prefix: zz/zt/zb scroll actions; bad key cancels" {
    var s = State.init();
    try testing.expectEqual(.pending, tag(handle(&s, press('z'), Keymaps.normal)));
    const r = handle(&s, press('z'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.scroll_cursor_center, r.action.action);
    // scrolls are view-only: '.' must not replay them
    try testing.expectEqual(@as(?Repeat, null), s.last_repeat);

    var s2 = State.init();
    _ = handle(&s2, press('z'), Keymaps.normal);
    try testing.expectEqual(KeyEvent.ActionId.scroll_cursor_top, handle(&s2, press('t'), Keymaps.normal).action.action);

    var s3 = State.init();
    _ = handle(&s3, press('z'), Keymaps.normal);
    try testing.expectEqual(KeyEvent.ActionId.scroll_cursor_bottom, handle(&s3, press('b'), Keymaps.normal).action.action);

    // unknown second key: swallowed, prefix cleared
    var s4 = State.init();
    _ = handle(&s4, press('z'), Keymaps.normal);
    try testing.expectEqual(.pending, tag(handle(&s4, press('q'), Keymaps.normal)));
    try testing.expect(!s4.pending_z);
}

test "z prefix: za/zo/zc/zR/zM fold actions; not '.'-repeatable" {
    const cases = .{
        .{ 'a', KeyEvent.ActionId.fold_toggle },
        .{ 'o', KeyEvent.ActionId.fold_open },
        .{ 'c', KeyEvent.ActionId.fold_close },
        .{ 'R', KeyEvent.ActionId.fold_open_all },
        .{ 'M', KeyEvent.ActionId.fold_close_all },
    };
    inline for (cases) |c| {
        var s = State.init();
        try testing.expectEqual(.pending, tag(handle(&s, press('z'), Keymaps.normal)));
        const r = handle(&s, press(c[0]), Keymaps.normal);
        try testing.expectEqual(.action, tag(r));
        try testing.expectEqual(c[1], r.action.action);
        // folds are buffer/view state, not edits: '.' must not replay them
        try testing.expectEqual(@as(?Repeat, null), s.last_repeat);
    }
}

test "SPC TAB dispatches the 7 workspace actions (not '.'-repeatable)" {
    const cases = .{
        .{ 'n', KeyEvent.ActionId.workspace_new },
        .{ '.', KeyEvent.ActionId.workspace_pick },
        .{ 'r', KeyEvent.ActionId.workspace_rename },
        .{ 'd', KeyEvent.ActionId.workspace_delete },
        .{ 'x', KeyEvent.ActionId.workspace_kill_session },
        .{ '[', KeyEvent.ActionId.workspace_prev },
        .{ ']', KeyEvent.ActionId.workspace_next },
    };
    inline for (cases) |c| {
        var s = State.init();
        try testing.expectEqual(.pending, tag(handle(&s, press(' '), Keymaps.normal)));
        try testing.expectEqual(.pending, tag(handle(&s, .{ .codepoint = vaxis.Key.tab }, Keymaps.normal)));
        const r = handle(&s, press(c[0]), Keymaps.normal);
        try testing.expectEqual(.action, tag(r));
        try testing.expectEqual(c[1], r.action.action);
        try testing.expectEqual(@as(?Repeat, null), s.last_repeat);
    }
}

test "SPC a dispatches the AI chat toggle (not '.'-repeatable)" {
    var s = State.init();
    try testing.expectEqual(.pending, tag(handle(&s, press(' '), Keymaps.normal)));
    const r = handle(&s, press('a'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.ai_toggle, r.action.action);
    try testing.expectEqual(@as(?Repeat, null), s.last_repeat);
}

test "surround: ysw' adds with motion, ds( deletes, cs'\" changes" {
    var s = State.init();
    _ = handle(&s, press('y'), Keymaps.normal);
    _ = handle(&s, press('s'), Keymaps.normal);
    _ = handle(&s, press('w'), Keymaps.normal);
    const r = handle(&s, press('\''), Keymaps.normal);
    try testing.expectEqual(.surround, tag(r));
    try testing.expectEqual(@as(u8, '\''), r.surround.ch);
    try testing.expectEqual(Motion.Motion.word_next, r.surround.motion);
    try testing.expect(r.surround.op == .add);

    var s2 = State.init();
    _ = handle(&s2, press('d'), Keymaps.normal);
    _ = handle(&s2, press('s'), Keymaps.normal);
    const r2 = handle(&s2, press('('), Keymaps.normal);
    try testing.expectEqual(.surround, tag(r2));
    try testing.expect(r2.surround.op == .delete);
    try testing.expectEqual(@as(u8, '('), r2.surround.ch);

    var s3 = State.init();
    _ = handle(&s3, press('c'), Keymaps.normal);
    _ = handle(&s3, press('s'), Keymaps.normal);
    _ = handle(&s3, press('\''), Keymaps.normal);
    const r3 = handle(&s3, press('"'), Keymaps.normal);
    try testing.expectEqual(.surround, tag(r3));
    try testing.expect(r3.surround.op == .change);
    try testing.expectEqual(@as(u8, '"'), r3.surround.ch);

    // ysiw: text object feeds the surround add
    var s4 = State.init();
    _ = handle(&s4, press('y'), Keymaps.normal);
    _ = handle(&s4, press('s'), Keymaps.normal);
    _ = handle(&s4, press('i'), Keymaps.normal);
    _ = handle(&s4, press('w'), Keymaps.normal);
    const r4 = handle(&s4, press('('), Keymaps.normal);
    try testing.expectEqual(.surround, tag(r4));
    try testing.expectEqual(TextObject.Kind.inner_word, r4.surround.text_object);

    // Esc cancels a pending surround sequence
    var s5 = State.init();
    _ = handle(&s5, press('d'), Keymaps.normal);
    _ = handle(&s5, press('s'), Keymaps.normal);
    const r5 = handle(&s5, esc(), Keymaps.normal);
    try testing.expectEqual(.pending, tag(r5));
}

test "align: ga{motion}{char} and visual-ga{char}" {
    var s = State.init();
    _ = handle(&s, press('g'), Keymaps.normal);
    _ = handle(&s, press('a'), Keymaps.normal);
    _ = handle(&s, press('w'), Keymaps.normal);
    const r = handle(&s, press('='), Keymaps.normal);
    try testing.expectEqual(.align_lines, tag(r));
    try testing.expectEqual(@as(u8, '='), r.align_lines.char);
    try testing.expectEqual(Motion.Motion.word_next, r.align_lines.motion);
    try testing.expect(!r.align_lines.selection);

    // gai{ — text object feeds the align
    var s2 = State.init();
    _ = handle(&s2, press('g'), Keymaps.normal);
    _ = handle(&s2, press('a'), Keymaps.normal);
    _ = handle(&s2, press('i'), Keymaps.normal);
    _ = handle(&s2, press('{'), Keymaps.normal);
    const r2 = handle(&s2, press('='), Keymaps.normal);
    try testing.expectEqual(.align_lines, tag(r2));
    try testing.expectEqual(TextObject.Kind.inner_brace, r2.align_lines.text_object);

    // visual mode: ga{char} directly
    var s3 = State.init();
    s3.mode = .visual_char;
    _ = handle(&s3, press('g'), Keymaps.normal);
    _ = handle(&s3, press('a'), Keymaps.normal);
    const r3 = handle(&s3, press('='), Keymaps.normal);
    try testing.expectEqual(.align_lines, tag(r3));
    try testing.expect(r3.align_lines.selection);
}

test "operator + text object: diw / ci( / yaw" {
    var s = State.init();
    _ = handle(&s, press('d'), Keymaps.normal);
    _ = handle(&s, press('i'), Keymaps.normal);
    const r = handle(&s, press('w'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.delete, r.op_motion.op);
    try testing.expectEqual(TextObject.Kind.inner_word, r.op_motion.text_object);

    var s2 = State.init();
    _ = handle(&s2, press('c'), Keymaps.normal);
    _ = handle(&s2, press('i'), Keymaps.normal);
    const r2 = handle(&s2, press('('), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r2));
    try testing.expectEqual(KeyEvent.ActionId.change, r2.op_motion.op);
    try testing.expectEqual(TextObject.Kind.inner_paren, r2.op_motion.text_object);

    var s3 = State.init();
    _ = handle(&s3, press('y'), Keymaps.normal);
    _ = handle(&s3, press('a'), Keymaps.normal);
    const r3 = handle(&s3, press('w'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r3));
    try testing.expectEqual(KeyEvent.ActionId.yank, r3.op_motion.op);
    try testing.expectEqual(TextObject.Kind.around_word, r3.op_motion.text_object);

    // Esc cancels a pending text object
    var s4 = State.init();
    _ = handle(&s4, press('d'), Keymaps.normal);
    _ = handle(&s4, press('i'), Keymaps.normal);
    const r4 = handle(&s4, esc(), Keymaps.normal);
    try testing.expectEqual(.pending, tag(r4));
}

test "operator + count after op: d2w" {
    var s = State.init();
    _ = handle(&s, press('d'), Keymaps.normal);
    _ = handle(&s, press('2'), Keymaps.normal);
    const r = handle(&s, press('w'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r));
    try testing.expectEqual(@as(u32, 2), r.op_motion.count);
}

test "d0 deletes to column 0 (0 is a motion, not a count)" {
    var s = State.init();
    _ = handle(&s, press('d'), Keymaps.normal);
    const r = handle(&s, press('0'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r));
    try testing.expectEqual(Motion.Motion.line_start_bol, r.op_motion.motion);
    try testing.expect(r.op_motion.exclusive_end);
}

test "f + x → motion find with args.ch='x'; ;/, repeat via last" {
    var s = State.init();
    _ = handle(&s, press('f'), Keymaps.normal);
    const r = handle(&s, press('x'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r));
    try testing.expectEqual(Motion.Motion.find, r.motion.motion);
    try testing.expectEqual(@as(u8, 'x'), r.motion.args.ch);

    // ';' repeats the same find
    const r2 = handle(&s, press(';'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r2));
    try testing.expectEqual(Motion.Motion.find, r2.motion.motion);
    try testing.expectEqual(@as(u8, 'x'), r2.motion.args.ch);

    // ',' repeats backwards
    const r3 = handle(&s, press(','), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r3));
    try testing.expectEqual(Motion.Motion.find_back, r3.motion.motion);
    try testing.expectEqual(@as(u8, 'x'), r3.motion.args.ch);
}

test "dt/ct: forward till is inclusive for operators; T stays exclusive" {
    // The range layer uses `inclusive` to include the landing character.
    // Forward t lands on the char before the target and vim includes it
    // (dt_ on "stdout_buffer" leaves "std_buffer"); backward T excludes
    // the char after the target (dT_ on "abc_def" leaves "abc_f").
    var s = State.init();
    _ = handle(&s, press('d'), Keymaps.normal);
    _ = handle(&s, press('t'), Keymaps.normal);
    const r = handle(&s, press('_'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r));
    try testing.expectEqual(Motion.Motion.till, r.op_motion.motion);
    try testing.expect(r.op_motion.inclusive);

    var s2 = State.init();
    _ = handle(&s2, press('d'), Keymaps.normal);
    _ = handle(&s2, press('T'), Keymaps.normal);
    const r2 = handle(&s2, press('_'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r2));
    try testing.expectEqual(Motion.Motion.till_back, r2.op_motion.motion);
    try testing.expect(!r2.op_motion.inclusive);

    // find f/F remain inclusive (they always were): dfx keeps x.
    var s3 = State.init();
    _ = handle(&s3, press('d'), Keymaps.normal);
    _ = handle(&s3, press('f'), Keymaps.normal);
    const r3 = handle(&s3, press('x'), Keymaps.normal);
    try testing.expect(r3.op_motion.inclusive);
}

test "dfx: operator + find motion" {
    var s = State.init();
    _ = handle(&s, press('d'), Keymaps.normal);
    _ = handle(&s, press('f'), Keymaps.normal);
    const r = handle(&s, press('x'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r));
    try testing.expectEqual(Motion.Motion.find, r.op_motion.motion);
    try testing.expectEqual(@as(u8, 'x'), r.op_motion.args.ch);
}

test "f] / f[ take the bracket as the find target (not the ]d diagnostic prefix)" {
    var s = State.init();
    _ = handle(&s, press('f'), Keymaps.normal);
    const r = handle(&s, press(']'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r));
    try testing.expectEqual(Motion.Motion.find, r.motion.motion);
    try testing.expectEqual(@as(u8, ']'), r.motion.args.ch);

    var s2 = State.init();
    _ = handle(&s2, press('t'), Keymaps.normal);
    const r2 = handle(&s2, press('['), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r2));
    try testing.expectEqual(Motion.Motion.till, r2.motion.motion);
    try testing.expectEqual(@as(u8, '['), r2.motion.args.ch);
}

test "d] cancels the pending operator instead of arming the diagnostic prefix" {
    // vim: ']' is not a motion, so the pending 'd' is cancelled; the next
    // 'w' is a plain motion, not a delete.
    var s = State.init();
    _ = handle(&s, press('d'), Keymaps.normal);
    _ = handle(&s, press(']'), Keymaps.normal);
    _ = handle(&s, press('j'), Keymaps.normal);
    const r = handle(&s, press('w'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r));
    try testing.expectEqual(Motion.Motion.word_next, r.motion.motion);
}

test "W/E/B and gE map to big-word motions; f accepts CJK targets" {
    var s = State.init();
    const rw = handle(&s, press('W'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(rw));
    try testing.expectEqual(Motion.Motion.word_next_big, rw.motion.motion);
    const re = handle(&s, press('E'), Keymaps.normal);
    try testing.expectEqual(Motion.Motion.word_next_end_big, re.motion.motion);
    const rb = handle(&s, press('B'), Keymaps.normal);
    try testing.expectEqual(Motion.Motion.word_prev_big, rb.motion.motion);

    var s2 = State.init();
    _ = handle(&s2, press('g'), Keymaps.normal);
    const rge = handle(&s2, press('E'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(rge));
    try testing.expectEqual(Motion.Motion.word_prev_end_big, rge.motion.motion);

    // f + 世 must keep the full codepoint, not truncate to one byte.
    var s3 = State.init();
    _ = handle(&s3, press('f'), Keymaps.normal);
    const rf = handle(&s3, press(0x4E16), Keymaps.normal);
    try testing.expectEqual(.motion, tag(rf));
    try testing.expectEqual(Motion.Motion.find, rf.motion.motion);
    try testing.expectEqual(@as(u21, 0x4E16), rf.motion.args.ch);
    const rs = handle(&s3, press(';'), Keymaps.normal);
    try testing.expectEqual(@as(u21, 0x4E16), rs.motion.args.ch);

    // Some terminals report the character only in key.text.
    var s4 = State.init();
    _ = handle(&s4, press('f'), Keymaps.normal);
    const rt = handle(&s4, .{ .codepoint = 0, .text = "界" }, Keymaps.normal);
    try testing.expectEqual(.motion, tag(rt));
    try testing.expectEqual(@as(u21, 0x754C), rt.motion.args.ch);
}

test "]d / [d still emit diagnostic navigation from a clean state" {
    var s = State.init();
    _ = handle(&s, press(']'), Keymaps.normal);
    const r = handle(&s, press('d'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.diagnostic_next, r.action.action);

    var s2 = State.init();
    _ = handle(&s2, press('['), Keymaps.normal);
    const r2 = handle(&s2, press('d'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r2));
    try testing.expectEqual(KeyEvent.ActionId.diagnostic_prev, r2.action.action);
}

test "gg → goto_first_line; ge → word_prev_end; G → goto_last_line" {
    var s = State.init();
    _ = handle(&s, press('g'), Keymaps.normal);
    const r = handle(&s, press('g'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r));
    try testing.expectEqual(Motion.Motion.first_line, r.motion.motion);

    // ge = end of previous word
    var s2 = State.init();
    _ = handle(&s2, press('g'), Keymaps.normal);
    const r2 = handle(&s2, press('e'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r2));
    try testing.expectEqual(Motion.Motion.word_prev_end, r2.motion.motion);

    var s3 = State.init();
    const r3 = handle(&s3, press('G'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r3));
    try testing.expectEqual(Motion.Motion.last_line, r3.motion.motion);
}

test ": → command_mode; u → action undo; . → repeat_last" {
    var s = State.init();
    const r = handle(&s, press(':'), Keymaps.normal);
    try testing.expectEqual(.command_mode, tag(r));
    try testing.expectEqual(Mode.command, s.mode);

    var s2 = State.init();
    const r2 = handle(&s2, press('u'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r2));
    try testing.expectEqual(KeyEvent.ActionId.undo, r2.action.action);
    // undo is not a "change" (vim: '.' does not repeat it) → not recorded
    try testing.expectEqual(@as(?KeyEvent.ActionId, null), s2.last_action);

    const r3 = handle(&s2, press('.'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r3));
    try testing.expectEqual(KeyEvent.ActionId.repeat_last, r3.action.action);
    // '.' must not overwrite the recorded action either
    try testing.expectEqual(@as(?KeyEvent.ActionId, null), s2.last_action);

    // a repeatable action IS recorded for '.' replay
    var s3 = State.init();
    const r4 = handle(&s3, press('i'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r4));
    try testing.expectEqual(KeyEvent.ActionId.insert_mode, r4.action.action);
    try testing.expectEqual(KeyEvent.ActionId.insert_mode, s3.last_action.?);
    try testing.expectEqual(@as(std.meta.Tag(Repeat), .action), std.meta.activeTag(s3.last_repeat.?));
    try testing.expectEqual(KeyEvent.ActionId.insert_mode, s3.last_repeat.?.action.action);
}

test "'.' repeat snapshot: operator+motion records the full combo" {
    var s = State.init();
    // dw — operator 'd' then motion 'w'
    const r1 = handle(&s, press('d'), Keymaps.normal);
    try testing.expectEqual(.pending, tag(r1));
    const r2 = handle(&s, press('w'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r2));
    try testing.expectEqual(@as(?Repeat, null), s.last_repeat);
    s.rememberOperator(r2.op_motion);
    try testing.expectEqual(@as(std.meta.Tag(Repeat), .op), std.meta.activeTag(s.last_repeat.?));
    const rep = s.last_repeat.?.op;
    try testing.expectEqual(KeyEvent.ActionId.delete, rep.op);
    try testing.expectEqual(Motion.Motion.word_next, rep.motion);
    try testing.expect(rep.exclusive_end); // w is a character-wise (exclusive) motion
    try testing.expectEqual(@as(?TextObject.Kind, null), rep.text_object);

    // dd — whole-line sentinel, also repeatable
    var s2 = State.init();
    _ = handle(&s2, press('d'), Keymaps.normal);
    const r3 = handle(&s2, press('d'), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r3));
    s2.rememberOperator(r3.op_motion);
    try testing.expectEqual(@as(std.meta.Tag(Repeat), .op), std.meta.activeTag(s2.last_repeat.?));
    try testing.expectEqual(Motion.Motion.line_start, s2.last_repeat.?.op.motion);
    try testing.expect(!s2.last_repeat.?.op.exclusive_end);

    // ci( — text object combo
    var s3 = State.init();
    _ = handle(&s3, press('c'), Keymaps.normal);
    _ = handle(&s3, press('i'), Keymaps.normal);
    const r4 = handle(&s3, press('('), Keymaps.normal);
    try testing.expectEqual(.op_motion, tag(r4));
    s3.rememberOperator(r4.op_motion);
    try testing.expectEqual(@as(std.meta.Tag(Repeat), .op), std.meta.activeTag(s3.last_repeat.?));
    try testing.expectEqual(TextObject.Kind.inner_paren, s3.last_repeat.?.op.text_object.?);
}

test "i → insert mode; unbound insert key → insert_char" {
    var s = State.init();
    const r = handle(&s, press('i'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.insert_mode, r.action.action);
    try testing.expectEqual(Mode.insert, s.mode);

    const r2 = handle(&s, press('x'), Keymaps.insert);
    try testing.expectEqual(.action, tag(r2));
    try testing.expectEqual(KeyEvent.ActionId.insert_char, r2.action.action);
}

test "insert: Esc → to_normal" {
    var s = State.init();
    s.mode = .insert;
    const r = handle(&s, esc(), Keymaps.insert);
    try testing.expectEqual(.to_normal, tag(r));
    try testing.expectEqual(Mode.normal, s.mode);
}

test "insert: j then k → to_normal (k is not inserted)" {
    var s = State.init();
    s.mode = .insert;
    const r1 = handle(&s, press('j'), Keymaps.insert);
    try testing.expectEqual(.action, tag(r1));
    try testing.expectEqual(KeyEvent.ActionId.insert_char, r1.action.action);
    const r2 = handle(&s, press('k'), Keymaps.insert);
    try testing.expectEqual(.to_normal, tag(r2));
    try testing.expectEqual(Mode.normal, s.mode);

    // a lone 'k' (not after 'j') is inserted
    var s2 = State.init();
    s2.mode = .insert;
    const r3 = handle(&s2, press('k'), Keymaps.insert);
    try testing.expectEqual(.action, tag(r3));
    try testing.expectEqual(KeyEvent.ActionId.insert_char, r3.action.action);
}

test "insert: Ctrl-c → to_normal" {
    var s = State.init();
    s.mode = .insert;
    const r = handle(&s, .{ .codepoint = 'c', .mods = .{ .ctrl = true } }, Keymaps.insert);
    try testing.expectEqual(.to_normal, tag(r));
    try testing.expectEqual(Mode.normal, s.mode);
}

test "visual: v → visual_char; h → motion with exclusive_end" {
    var s = State.init();
    const r = handle(&s, press('v'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.visual_char, r.action.action);
    try testing.expectEqual(Mode.visual_char, s.mode);

    const r2 = handle(&s, press('h'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r2));
    try testing.expectEqual(Motion.Motion.left, r2.motion.motion);
    try testing.expect(r2.motion.exclusive_end);
}

fn expectVisualGc(mode: Mode) !void {
    var s = State.init();
    s.mode = mode;
    // 'g' alone is only the prefix: no action/motion is emitted and the mode
    // is untouched.
    try testing.expectEqual(.pending, tag(handle(&s, press('g'), Keymaps.normal)));
    try testing.expect(s.pending_g);
    try testing.expectEqual(mode, s.mode);
    // The second key completes the TWO-key visual `gc`. The visual direct
    // `c` shortcut (change/delete the selection) must not consume it.
    const r = handle(&s, press('c'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.toggle_comment_line, r.action.action);
    // The prefix is consumed; exiting Visual is the App's job after a
    // successful toggle (Mode never edits the document itself).
    try testing.expect(!s.pending_g);
    try testing.expect(!s.pending_gc);
    try testing.expectEqual(mode, s.mode);
}

test "visual gc: g+c emits toggle_comment_line (not change) in v/V/Ctrl-v" {
    try expectVisualGc(.visual_char);
    try expectVisualGc(.visual_line);
    try expectVisualGc(.visual_block);
}

test "visual gc: v, V and Ctrl-v entry then gc toggles comments" {
    var sc = State.init();
    _ = handle(&sc, press('v'), Keymaps.normal);
    try testing.expectEqual(Mode.visual_char, sc.mode);
    _ = handle(&sc, press('g'), Keymaps.normal);
    const rc = handle(&sc, press('c'), Keymaps.normal);
    try testing.expectEqual(.action, tag(rc));
    try testing.expectEqual(KeyEvent.ActionId.toggle_comment_line, rc.action.action);

    var sl = State.init();
    _ = handle(&sl, press('V'), Keymaps.normal);
    try testing.expectEqual(Mode.visual_line, sl.mode);
    _ = handle(&sl, press('g'), Keymaps.normal);
    const rl = handle(&sl, press('c'), Keymaps.normal);
    try testing.expectEqual(.action, tag(rl));
    try testing.expectEqual(KeyEvent.ActionId.toggle_comment_line, rl.action.action);

    var sb = State.init();
    _ = handle(&sb, .{ .codepoint = 'v', .mods = .{ .ctrl = true } }, Keymaps.normal);
    try testing.expectEqual(Mode.visual_block, sb.mode);
    _ = handle(&sb, press('g'), Keymaps.normal);
    const rb = handle(&sb, press('c'), Keymaps.normal);
    try testing.expectEqual(.action, tag(rb));
    try testing.expectEqual(KeyEvent.ActionId.toggle_comment_line, rb.action.action);
}

test "visual gc: Esc after g clears the prefix without editing" {
    var s = State.init();
    s.mode = .visual_line;
    _ = handle(&s, press('g'), Keymaps.normal);
    try testing.expect(s.pending_g);
    // Esc in Visual exits to Normal and clears the pending gc prefix; no
    // action is emitted (nothing is toggled, no text changes).
    const r = handle(&s, esc(), Keymaps.normal);
    try testing.expectEqual(.to_normal, tag(r));
    try testing.expectEqual(Mode.normal, s.mode);
    try testing.expect(!s.pending_g);
    try testing.expect(!s.pending_gc);
    try testing.expect(idle(&s));
    // The next key starts a fresh command, not a comment toggle.
    const rj = handle(&s, press('j'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(rj));
    try testing.expectEqual(Motion.Motion.down, rj.motion.motion);
}

test "normal gcc: g c c still toggles; g then Esc cancels" {
    var s = State.init();
    try testing.expectEqual(.pending, tag(handle(&s, press('g'), Keymaps.normal)));
    try testing.expectEqual(.pending, tag(handle(&s, press('c'), Keymaps.normal)));
    try testing.expect(s.pending_gc);
    const r = handle(&s, press('c'), Keymaps.normal);
    try testing.expectEqual(.action, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.toggle_comment_line, r.action.action);
    try testing.expect(!s.pending_g);
    try testing.expect(!s.pending_gc);

    var s2 = State.init();
    _ = handle(&s2, press('g'), Keymaps.normal);
    try testing.expectEqual(.pending, tag(handle(&s2, esc(), Keymaps.normal)));
    try testing.expect(idle(&s2));
    // After Esc, 'c' is the ordinary change operator, never a comment toggle.
    try testing.expectEqual(.pending, tag(handle(&s2, press('c'), Keymaps.normal)));
    try testing.expectEqual(@as(?KeyEvent.ActionId, .change), s2.pending_op);
}

test "visual: direct c/d/y without the g prefix keep their meaning" {
    var sc = State.init();
    sc.mode = .visual_line;
    const rc = handle(&sc, press('c'), Keymaps.normal);
    try testing.expectEqual(.action, tag(rc));
    try testing.expectEqual(KeyEvent.ActionId.change, rc.action.action);

    var sd = State.init();
    sd.mode = .visual_char;
    const rd = handle(&sd, press('d'), Keymaps.normal);
    try testing.expectEqual(.action, tag(rd));
    try testing.expectEqual(KeyEvent.ActionId.delete, rd.action.action);

    var sy = State.init();
    sy.mode = .visual_block;
    const ry = handle(&sy, press('y'), Keymaps.normal);
    try testing.expectEqual(.action, tag(ry));
    try testing.expectEqual(KeyEvent.ActionId.yank, ry.action.action);
}

test "visual: a pending g prefix outranks the direct d/c/y shortcuts" {
    // gd in Visual resolves through the g-prefix parser (definition), it
    // never deletes the selection.
    var sd = State.init();
    sd.mode = .visual_line;
    _ = handle(&sd, press('g'), Keymaps.normal);
    const rd = handle(&sd, press('d'), Keymaps.normal);
    try testing.expectEqual(.action, tag(rd));
    try testing.expectEqual(KeyEvent.ActionId.definition, rd.action.action);

    // gy is not a g command: the sequence is cancelled, nothing is yanked.
    var sy = State.init();
    sy.mode = .visual_char;
    _ = handle(&sy, press('g'), Keymaps.normal);
    const ry = handle(&sy, press('y'), Keymaps.normal);
    try testing.expectEqual(.pending, tag(ry));
    try testing.expect(!sy.pending_g);
}

test "Esc cancels pending count and pending operator" {
    var s = State.init();
    _ = handle(&s, press('5'), Keymaps.normal);
    _ = handle(&s, esc(), Keymaps.normal);
    const r = handle(&s, press('j'), Keymaps.normal);
    try testing.expectEqual(@as(u32, 1), r.motion.count);

    var s2 = State.init();
    _ = handle(&s2, press('d'), Keymaps.normal);
    _ = handle(&s2, esc(), Keymaps.normal);
    const r2 = handle(&s2, press('j'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r2)); // not op_motion
}

test "command mode: Esc exits to normal" {
    var s = State.init();
    _ = handle(&s, press(':'), Keymaps.normal);
    const r = handle(&s, esc(), Keymaps.normal);
    try testing.expectEqual(.to_normal, tag(r));
    try testing.expectEqual(Mode.normal, s.mode);
}

test "Ctrl+a / Ctrl+x → action increment / decrement" {
    var s = State.init();
    const r = handle(&s, .{ .codepoint = 'a', .mods = .{ .ctrl = true } }, Keymaps.normal);
    try testing.expectEqual(.action, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.increment, r.action.action);

    var s2 = State.init();
    const r2 = handle(&s2, .{ .codepoint = 'x', .mods = .{ .ctrl = true } }, Keymaps.normal);
    try testing.expectEqual(.action, tag(r2));
    try testing.expectEqual(KeyEvent.ActionId.decrement, r2.action.action);
}

test "visual Ctrl+a / Ctrl+x fall through to the plain increment actions" {
    var s = State.init();
    s.mode = .visual_char;
    const r = handle(&s, .{ .codepoint = 'a', .mods = .{ .ctrl = true } }, Keymaps.normal);
    try testing.expectEqual(.action, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.increment, r.action.action);

    var s2 = State.init();
    s2.mode = .visual_line;
    const r2 = handle(&s2, .{ .codepoint = 'x', .mods = .{ .ctrl = true } }, Keymaps.normal);
    try testing.expectEqual(.action, tag(r2));
    try testing.expectEqual(KeyEvent.ActionId.decrement, r2.action.action);
}

test "g Ctrl+a: visual → increment_visual, normal → increment; g Ctrl+x → decrement" {
    // normal mode: g Ctrl+a ≡ Ctrl+a
    var s = State.init();
    _ = handle(&s, press('g'), Keymaps.normal);
    const r = handle(&s, .{ .codepoint = 'a', .mods = .{ .ctrl = true } }, Keymaps.normal);
    try testing.expectEqual(.action, tag(r));
    try testing.expectEqual(KeyEvent.ActionId.increment, r.action.action);

    // normal g Ctrl+x ≡ Ctrl+x
    var s2 = State.init();
    _ = handle(&s2, press('g'), Keymaps.normal);
    const r2 = handle(&s2, .{ .codepoint = 'x', .mods = .{ .ctrl = true } }, Keymaps.normal);
    try testing.expectEqual(.action, tag(r2));
    try testing.expectEqual(KeyEvent.ActionId.decrement, r2.action.action);

    // visual mode: g Ctrl+a emits the column-increment action
    var s3 = State.init();
    s3.mode = .visual_line;
    _ = handle(&s3, press('g'), Keymaps.normal);
    const r3 = handle(&s3, .{ .codepoint = 'a', .mods = .{ .ctrl = true } }, Keymaps.normal);
    try testing.expectEqual(.action, tag(r3));
    try testing.expectEqual(KeyEvent.ActionId.increment_visual, r3.action.action);

    // visual mode: g Ctrl+x emits the column-decrement action
    var s4 = State.init();
    s4.mode = .visual_block;
    _ = handle(&s4, press('g'), Keymaps.normal);
    const r4 = handle(&s4, .{ .codepoint = 'x', .mods = .{ .ctrl = true } }, Keymaps.normal);
    try testing.expectEqual(.action, tag(r4));
    try testing.expectEqual(KeyEvent.ActionId.decrement_visual, r4.action.action);

    // plain 'g' then 'a' (no ctrl) is still the align sequence, not increment
    var s5 = State.init();
    _ = handle(&s5, press('g'), Keymaps.normal);
    const r5 = handle(&s5, press('a'), Keymaps.normal);
    try testing.expectEqual(.pending, tag(r5));
}

test "macro: q{reg} emits record; invalid register cancels the sequence" {
    var s = State.init();
    try testing.expectEqual(.pending, tag(handle(&s, press('q'), Keymaps.normal)));
    const r = handle(&s, press('a'), Keymaps.normal);
    try testing.expectEqual(.macro, tag(r));
    try testing.expect(r.macro.op == .record);
    try testing.expectEqual(@as(u8, 'a'), r.macro.reg);

    // not a register name: the whole sequence is cancelled, like vim, and
    // the bad key does not leak through as its own command
    var s2 = State.init();
    _ = handle(&s2, press('q'), Keymaps.normal);
    try testing.expectEqual(.pending, tag(handle(&s2, press('1'), Keymaps.normal)));
    const r2 = handle(&s2, press('j'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r2)); // fresh command, count 1
    try testing.expectEqual(@as(u32, 1), r2.motion.count);

    // Esc cancels the pending register
    var s3 = State.init();
    _ = handle(&s3, press('@'), Keymaps.normal);
    try testing.expectEqual(.pending, tag(handle(&s3, esc(), Keymaps.normal)));
    try testing.expectEqual(@as(?KeyEvent.ActionId, null), s3.pending_macro);
}

test "macro: @a plays, 3@a carries the count, @@ repeats the last register" {
    var s = State.init();
    try testing.expectEqual(.pending, tag(handle(&s, press('@'), Keymaps.normal)));
    const r = handle(&s, press('a'), Keymaps.normal);
    try testing.expectEqual(.macro, tag(r));
    try testing.expect(r.macro.op == .play);
    try testing.expectEqual(@as(u8, 'a'), r.macro.reg);
    try testing.expectEqual(@as(u32, 1), r.macro.count);

    // count prefix applies to playback (3@b plays b three times)
    var s2 = State.init();
    _ = handle(&s2, press('3'), Keymaps.normal);
    _ = handle(&s2, press('@'), Keymaps.normal);
    const r2 = handle(&s2, press('b'), Keymaps.normal);
    try testing.expectEqual(.macro, tag(r2));
    try testing.expectEqual(@as(u8, 'b'), r2.macro.reg);
    try testing.expectEqual(@as(u32, 3), r2.macro.count);

    // @@ — the '@' sentinel; the caller resolves the last played register
    var s3 = State.init();
    _ = handle(&s3, press('@'), Keymaps.normal);
    const r3 = handle(&s3, press('@'), Keymaps.normal);
    try testing.expectEqual(.macro, tag(r3));
    try testing.expect(r3.macro.op == .play);
    try testing.expectEqual(@as(u8, '@'), r3.macro.reg);

    // q stays normal-mode only (swallowed in visual), but @ arms the
    // register sequence in visual too (vim :'<,'>normal! @{reg})
    var s4 = State.init();
    s4.mode = .visual_char;
    try testing.expectEqual(.pending, tag(handle(&s4, press('q'), Keymaps.normal)));
    try testing.expectEqual(@as(?KeyEvent.ActionId, null), s4.pending_macro);
    try testing.expectEqual(.pending, tag(handle(&s4, press('@'), Keymaps.normal)));
    const r4 = handle(&s4, press('q'), Keymaps.normal);
    try testing.expectEqual(.macro, tag(r4));
    try testing.expect(r4.macro.op == .play);
    try testing.expectEqual(@as(u8, 'q'), r4.macro.reg);

    // visual-line mode: count prefix still applies (3@a → 3 plays per line)
    var s5 = State.init();
    s5.mode = .visual_line;
    _ = handle(&s5, press('3'), Keymaps.normal);
    _ = handle(&s5, press('@'), Keymaps.normal);
    const r5 = handle(&s5, press('a'), Keymaps.normal);
    try testing.expectEqual(.macro, tag(r5));
    try testing.expect(r5.macro.op == .play);
    try testing.expectEqual(@as(u8, 'a'), r5.macro.reg);
    try testing.expectEqual(@as(u32, 3), r5.macro.count);

    // invalid register in visual cancels the sequence, selection intact
    var s6 = State.init();
    s6.mode = .visual_char;
    _ = handle(&s6, press('@'), Keymaps.normal);
    try testing.expectEqual(.pending, tag(handle(&s6, press('1'), Keymaps.normal)));
    try testing.expectEqual(Mode.visual_char, s6.mode);

    // register letters colliding with the visual shortcuts (y/d/c/o) still
    // reach the pending register slot, not the yank/delete/flip handlers
    var s7 = State.init();
    s7.mode = .visual_line;
    _ = handle(&s7, press('@'), Keymaps.normal);
    const r7 = handle(&s7, press('y'), Keymaps.normal);
    try testing.expectEqual(.macro, tag(r7));
    try testing.expect(r7.macro.op == .play);
    try testing.expectEqual(@as(u8, 'y'), r7.macro.reg);

    // same precedence for find targets: visual fd finds 'd', not deletes
    var s8 = State.init();
    s8.mode = .visual_char;
    _ = handle(&s8, press('f'), Keymaps.normal);
    const r8 = handle(&s8, press('d'), Keymaps.normal);
    try testing.expectEqual(.motion, tag(r8));
    try testing.expectEqual(Motion.Motion.find, r8.motion.motion);
    try testing.expectEqual(@as(u8, 'd'), r8.motion.args.ch);
}

test "macro: q as an operator argument does not arm the register sequence" {
    // dq — q is not a motion: the pending operator is cancelled (vim), and
    // no register char is awaited afterwards
    var s = State.init();
    _ = handle(&s, press('d'), Keymaps.normal);
    try testing.expectEqual(.pending, tag(handle(&s, press('q'), Keymaps.normal)));
    try testing.expectEqual(@as(?KeyEvent.ActionId, null), s.pending_op);
    try testing.expectEqual(@as(?KeyEvent.ActionId, null), s.pending_macro);
    // idle() reports the clean state, so the NEXT q would be a top-level
    // command (the recording stop key)
    try testing.expect(idle(&s));
    // while a sequence is pending (f awaiting its target), not idle
    _ = handle(&s, press('f'), Keymaps.normal);
    try testing.expect(!idle(&s));
}

test "search keys: Space-h completes immediately and Git actions moved to Space-g" {
    const t = std.testing;
    var state = State{};
    try t.expect(handle(&state, .{ .codepoint = ' ' }, Keymaps.normal) == .pending);
    const clear = handle(&state, .{ .codepoint = 'h' }, Keymaps.normal);
    try t.expectEqual(KeyEvent.ActionId.search_clear, clear.action.action);
    try t.expect(idle(&state));
    const move = handle(&state, .{ .codepoint = 'j' }, Keymaps.normal);
    try t.expectEqual(Motion.Motion.down, move.motion.motion);
    for ([_]u8{ 's', 'r', 'p', 'v' }, [_]KeyEvent.ActionId{ .hunk_stage, .hunk_reset, .hunk_preview, .git_review }) |tail, action| {
        _ = handle(&state, .{ .codepoint = ' ' }, Keymaps.normal);
        _ = handle(&state, .{ .codepoint = 'g' }, Keymaps.normal);
        try t.expect(leaderPending(&state));
        try t.expectEqual(action, handle(&state, .{ .codepoint = tail }, Keymaps.normal).action.action);
        try t.expect(idle(&state));
    }
    _ = handle(&state, .{ .codepoint = ' ' }, Keymaps.normal);
    _ = handle(&state, .{ .codepoint = 'g' }, Keymaps.normal);
    _ = handle(&state, .{ .codepoint = vaxis.Key.escape }, Keymaps.normal);
    try t.expect(idle(&state));
}
