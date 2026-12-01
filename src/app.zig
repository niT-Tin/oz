//! oz App: editor state, input handling, rendering — split out of
//! src/main.zig (physical move, zero behavior change). Per-domain
//! method groups live in src/app/<domain>.zig and surface through
//! the decl aliases at the bottom of the App struct.

const std = @import("std");
const vaxis = @import("vaxis");
const buffer = @import("buffer/root.zig");
const editor = @import("editor/root.zig");
const util = @import("util/root.zig");
const syntax = @import("syntax.zig");
const lsp = @import("lsp/client.zig");
const lsp_types = @import("lsp/types.zig");
const lsp_diag = @import("lsp/diagnostics.zig");
const lsp_nav = @import("lsp/navigation.zig");
const json_rpc = @import("util/json_rpc.zig");
const theme = @import("theme.zig");
const icons = @import("icons.zig");
const keymap_list = @import("editor/keymap_list.zig");
const git = @import("git.zig");
const term = @import("term.zig");

const autil = @import("app/util.zig");
const app_view = @import("app/view_state.zig");
const split_layout = @import("app/split_layout.zig");
const git_job = @import("app/git_job.zig");
const app_ai = @import("app/ai.zig");
const app_hints = @import("app/hints.zig");
const app_mouse = @import("app/mouse.zig");
const app_inline = @import("app/inline_ui.zig");
const app_agent_edit = @import("app/agent_edit_ui.zig");
const app_agent_terminal = @import("app/agent_terminal.zig");
const markdown = @import("app/markdown.zig");

const GitJobKind = git_job.GitJobKind;
const GitApplyOp = git_job.GitApplyOp;
const QueuedGitJob = git_job.QueuedGitJob;
const GitJob = git_job.GitJob;
const gitJobMain = git_job.gitJobMain;
const dupOrNull = git_job.dupOrNull;
const formatHm = git_job.formatHm;
const gitPreviewLineCount = git_job.gitPreviewLineCount;

/// Cells a '\t' occupies on screen (vim's shiftwidth-style expansion). The
/// renderer expands tabs to this many spaces; every width computation that
/// positions the cursor/ghost/menu must use the same value or columns drift.
pub const tab_width: u32 = 4;

/// Bottom chrome rows: one global status line. Every layout (editor rows,
/// rail rows, floats) reserves the same row so no content paints over it.
pub const status_row_count: u32 = 1;

/// Current-line blame CursorHold delay (ms) — nvim updatetime-style; the
/// ghost appears this long after the cursor settles (<leader>tb).
pub const blame_hold_ms: i64 = 1000;

/// Live gutter-mark hold (ms): while the user is typing (insert session) the
/// buffer-vs-HEAD diff is refreshed once typing has been quiet this long
/// (gitsigns debounce). The run loop polls during the hold so the refresh
/// fires without a keypress.
pub const git_marks_hold_ms: i64 = 400;

/// Discrete (non-insert) edit hold (ms): x/dd/o-exit/undo/paste etc. are
/// one-shot actions — the marks refresh this long after the edit so rapid
/// successive ops coalesce into one refresh while a single op still feels
/// near-instant. Insert-exit (Esc/jk) expires the hold immediately.
pub const git_discrete_hold_ms: i64 = 120;

/// Files larger than this skip current-line blame entirely (gitsigns'
/// max_file_length — blame on huge files is slow and useless).
pub const max_blame_lines: u32 = 40000;

/// LSP navigation request kinds (K / gd / gD / gr / gI / gs).
pub const NavAction = enum { none, hover, definition, declaration, references, implementation, signature };

/// Identity of one passive hint context. Movement back to the same byte,
/// or re-entering insert at the same position, must not revive an old
/// request: `epoch` records every intermediate invalidation, while the
/// remaining fields reject results that arrive after an observable context
/// change even if some future call site forgot to bump the epoch.
pub const PassiveFocus = struct { focus: u8, ai_focus: u8, agent_focus: bool, terminal_focus: bool };

/// Identity of one insert-mode completion request (pure module: see
/// app/completion_context.zig). App aliases it so completion.zig can build
/// contexts without importing app.zig recursively through this file.
pub const CompletionContext = @import("app/completion_context.zig").Context;

pub const PassiveNavContext = struct {
    epoch: u64,
    buffer_hash: u64,
    has_path: bool,
    window: usize,
    cursor: u32,
    edit_seq: u64,
    insert_session: u64,
    mode: u8,
    focus: u8,
    ai_focus: u8,
    agent_focus: bool,
    terminal_focus: bool,

    pub fn matches(self: PassiveNavContext, other: PassiveNavContext) bool {
        return self.epoch == other.epoch and
            self.buffer_hash == other.buffer_hash and
            self.has_path == other.has_path and
            self.window == other.window and
            self.cursor == other.cursor and
            self.edit_seq == other.edit_seq and
            self.insert_session == other.insert_session and
            self.mode == other.mode and
            self.focus == other.focus and
            self.ai_focus == other.ai_focus and
            self.agent_focus == other.agent_focus and
            self.terminal_focus == other.terminal_focus;
    }
};

/// An inlay hint: dim label shown inline at (line, character).
pub const InlayHint = struct { line: u32, character: u32, label: []const u8 };

pub const GitPreview = @import("app/git.zig").GitPreview;

// M2b1 navigator tabs + global note store (pure models live in app/*.zig)
pub const NavigatorTab = @import("app/navigator.zig").Tab;
pub const NoteStore = @import("app/note_store.zig").Store;
pub const Note = @import("app/note_store.zig").Note;

pub const LspStartJob = @import("app/lsp.zig").LspStartJob;

/// Pending 'r{char}' capture: the count from '3r', the char filled when the
/// next plain key arrives (normal mode only).
pub const ReplacePending = struct {
    count: u32 = 1,
    ch: u8 = 0,
};

/// Outward scope-highlight animation (snacks.indent.animate style "out"):
/// when the focused window's scope block changes, the highlight spreads from
/// the cursor line to the scope edges over `duration_ms` (linear, ~500ms —
/// "slow but not too slow"). The run loop polls while active so the spread
/// advances frame by frame without keypresses.
pub const ScopeAnim = struct {
    start_line: u32,
    end_line: u32,
    cursor_line: u32,
    start_ms: i128, // monotonic clock, ms
    pub const duration_ms: i128 = 500;
};

/// Cached tree-sitter spans for one buffer's visible byte range. The query
/// result depends only on the tree (identified by the buffer's history
/// revision) and the byte range, so while both are unchanged the renderer
/// reuses the previous frame's spans instead of re-running the query — the
/// common case for cursor movement inside a window and for the ~30 scope-
/// animation frames that repaint the same viewport. Owned via self.alloc
/// (the frame arena would free it before the next frame); see
/// clearSpanCache, which must be called when the buffer's text is replaced.
pub const SpanRangeCache = struct {
    revision: u64, // buf.history.revision when computed
    start: u32, // byte range the spans cover (inclusive start)
    end: u32, // byte range the spans cover (exclusive end)
    spans: []syntax.Span, // owned via self.alloc
};

/// Cached result of `syntax.Highlighter.scopeAt` for one (window, buffer)
/// pair. scopeAt walks the tree from the ROOT on every call — on a large
/// file that is a linear scan of the root's children, which is the single
/// most expensive thing in the render path. The result depends only on the
/// tree (identified by the buffer's history revision) and the queried byte,
/// so it is sound to reuse it while both are unchanged — e.g. the ~30
/// animation frames after a scope change, or split windows sharing a buffer.
pub const ScopeCache = struct {
    buf: usize, // buffers.items index
    win: usize, // windows.items index
    revision: u64, // buf.history.revision when computed
    cursor: u32, // cursor byte the scope was computed for
    start_line: u32,
    end_line: u32,
    indent_col: u32,
    has: bool,
};

pub const BlameGhostLabel = @import("app/git.zig").BlameGhostLabel;

pub const TermPane = @import("app/terminal.zig").TermPane;

pub const ClipTool = @import("app/clipboard.zig").ClipTool;

pub const RecordedKey = @import("app/macro.zig").RecordedKey;

pub const App = struct {
    /// One open document. `pt`/`history` own their allocations; the struct is
    /// moved between the list and the active slots (never copied-and-deinit'd).
    /// Cursor/viewport live in Window — the same buffer may be shown in
    /// several split windows with independent cursors.
    pub const Buffer = struct {
        pt: buffer.PieceTable,
        history: buffer.History,
        search_index: @import("editor/search.zig").Index = .{},
        path: ?[]u8 = null,
        disk: ?@import("buffer/file.zig").Baseline = null,
        dirty: bool = false,
        /// A non-empty pane has drawn this document at least once. The first
        /// resize can arrive after git or another wake requests a zero-size frame.
        line_index_frame_seen: bool = false,
        /// tree-sitter highlighter for THIS buffer (independent of any
        /// window) — lazily built on the first render of a window showing it,
        /// so every split window gets real highlighting for its own buffer.
        hl: ?syntax.Highlighter = null,
        /// Pane this buffer's tab belongs to in the split tab bar: the window
        /// that last SHOWED it. Each buffer's tab appears exactly once — in
        /// its owning pane's zone — and a buffer hidden from every pane keeps
        /// its tab in the pane it was last displayed in.
        last_win: usize = 0,
        /// history.revision at this buffer's last parse (incremental-parse
        /// bookkeeping; maxInt forces a full reparse).
        syntax_revision: u64 = 0,
        /// Cached merged visible spans from the last visibleSpansFor call
        /// (owned by this buffer, alloc'd with the app allocator; spans are
        /// tiny — one viewport's worth — so the copy is cheaper than the
        /// query+merge it skips). Valid iff `spans_cache_valid` and the key
        /// (syntax_revision, byte range) matches — non-scrolling keys then
        /// cost 0 syntax work instead of a full query+merge per frame.
        spans_cache: []syntax.Span = &.{},
        spans_cache_valid: bool = false,
        spans_cache_start: u32 = 0,
        spans_cache_end: u32 = 0,
        spans_cache_rev: u64 = 0,
        /// history.revision when this buffer's content was last sent to the
        /// LSP server (didOpen/didChange). Combined with the client's open
        /// set, equal revision ⇒ the server's copy is current, so a buffer
        /// switch back to it can skip the re-open and its full-text copy.
        lsp_synced_rev: u64 = 0,
        /// Closed folds (indent-detected, see editor/fold.zig), sorted by
        /// start line. Kept PER BUFFER, not per window: two splits showing
        /// the same buffer share the fold state, so za in one split is
        /// visible in the other (folds are a property of the document view
        /// of the buffer, like the dirty flag). Each entry carries an
        /// explicit anchor + header signature; edits transform the set
        /// (app/fold_edit.zig) instead of dropping it.
        folds: std.ArrayList(editor.fold.Closed) = .empty,
        /// Saved cursor/viewport per window that has shown this buffer (see
        /// app/view_state.zig). Owned here so it travels with the buffer
        /// across closes/workspace swaps and is freed with the document.
        views: app_view.Store = .{},
        /// Cached syntax spans for this buffer's last-rendered visible byte
        /// range (owned; see SpanRangeCache). null until the first render.
        span_cache: ?SpanRangeCache = null,
        /// Cached markdown decorations (syntax.Decor) for the last-rendered
        /// visible byte range — same (revision, byte range) keying as
        /// spans_cache. Empty for non-markdown buffers.
        decors_cache: []syntax.Decor = &.{},
        decors_cache_valid: bool = false,
        decors_cache_start: u32 = 0,
        decors_cache_end: u32 = 0,
        decors_cache_rev: u64 = 0,
        markdown_arena: ?std.heap.ArenaAllocator = null,
        markdown_layout: ?*markdown.Layout = null,
        markdown_cache_rev: u64 = 0,
        markdown_cache_top: u32 = 0,
        markdown_cache_rows: u32 = 0,
        markdown_cache_width: u32 = 0,
    };

    /// One split window: which buffer it shows plus its own cursor/viewport.
    pub const Window = struct {
        /// Stable identity for per-(window, buffer) saved views. List
        /// indices shift on close, so they must never be used as keys.
        id: u64 = 0,
        buf: usize = 0,
        cursor: u32 = 0,
        view_top: u32 = 0,
        /// Wrapped rows skipped within the first visible buffer line.
        view_wrap: u32 = 0,
        /// Set by zz/zt/zb (explicit scrolls): the render loop's
        /// "don't scroll past EOF leaving blank rows" pull-up is skipped
        /// while pinned, so zz near EOF still centers the cursor line
        /// with "~" filler rows below (vim behavior). The pin survives
        /// cursor movement INSIDE the viewport and clears only when the
        /// cursor forces the view to scroll — vim never snaps the window
        /// back just because the cursor moved.
        view_pinned: bool = false,
    };

    /// Split orientation (vim: :sp = horizontal split = stacked rows,
    /// :vs = vertical split = side-by-side columns).
    pub const SplitDir = enum { horizontal, vertical };

    /// Window layout tree. Leaves index into `windows`; splits divide the
    /// screen rectangle between two subtrees.
    pub const WinNode = union(enum) {
        leaf: usize,
        split: struct {
            dir: SplitDir,
            a: *WinNode,
            b: *WinNode,
        },
    };

    /// Window focus (vim Ctrl-w hjkl): which pane receives hjkl — the
    /// file-tree sidebar or the buffer. The sidebar keeps rendering either
    /// way; only the focused pane reacts to keys. Named `Focus` so the
    /// Workspace struct can swap it alongside the rest of the file-tree
    /// state (the tree is per workspace; see Workspace).
    pub const Focus = enum { buffer, navigator };

    /// Doom-Emacs-style workspace: one independent buffer set + window
    /// layout + file tree (swap-on-switch model, see docs/workspace-plan.md
    /// §2). The App fields `buffers`/`windows`/`win_root`/`current`/
    /// `current_win` and the file-tree fields (`filetree_root`/
    /// `filetree_rows`/`filetree_active`/`filetree_sel`/`filetree_top`/
    /// `focus`) ARE the current workspace's live state; the slot at
    /// `workspaces.items[current_ws]` is that workspace's moved-from shell
    /// holding only the owned `name`. Every OTHER slot stores a complete
    /// workspace (its fields bitwise-copied from the App fields when it
    /// was last active). Switching = store the App fields back into
    /// slot[cur], load slot[target] into the App fields and reset the target
    /// slot to a shell — see wsSwitchTo (src/app/workspace.zig).
    ///
    /// The file tree is PER WORKSPACE (workspace-plan §2.1: not shared):
    /// each workspace explores its own expansion/selection state, so the
    /// tree must travel with the swap exactly like buffers/windows. The
    /// rows list holds `*TreeNode` pointers into THIS workspace's own root,
    /// so root and rows are always stored/loaded together — never mixed
    /// across the swap.
    pub const Workspace = struct {
        name: []u8, // owned
        // non-current slots only; the current slot's are a moved-from shell
        buffers: std.ArrayList(Buffer),
        windows: std.ArrayList(Window),
        win_root: ?*WinNode,
        current: usize,
        current_win: usize,
        // file tree (per workspace; see above)
        filetree_root: ?*TreeNode = null,
        filetree_rows: std.ArrayList(FiletreeRow) = .empty,
        filetree_active: bool = false,
        filetree_sel: usize = 0,
        filetree_top: usize = 0,
        focus: Focus = .buffer,
        /// Absolute project root (owned, no trailing slash) the workspace's
        /// file tree / fuzzy file picker are rooted at. null = unset → fall
        /// back to the process cwd. Set when a file is opened interactively
        /// (openInBuffer); each workspace keeps its own, swapped exactly
        /// like the tree state.
        project_root: ?[]u8 = null,
    };

    io: std.Io,
    alloc: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
    /// Active color theme (persisted to ~/.cache/oz/theme, switchable at runtime).
    theme: theme.Theme,
    /// OZ_NO_ITALIC=1 keeps the palette but strips italic glyphs (fonts or
    /// terminals without a real italic variant still get a usable editor).
    italics_enabled: bool = true,
    /// Scope-range emphasis (issue #14): the restrained horizontal underline
    /// on the active block's header line. Default on; `OZ_NO_SCOPE_UNDERLINE=1`
    /// opts out without touching the guide-column scope highlight.
    scope_underline: bool = true,
    /// Issue #10 DEMO seam: `OZ_DEMO_FOCUS_FRAME=1` draws one outer focus
    /// frame around the buffer strip and every editor pane. Default off and
    /// not adopted — this is evidence for the design decision, not a UI
    /// change. When off every geometry helper below returns its historical
    /// value, so the default frame stays byte-for-byte unchanged.
    demo_focus_frame: bool = false,
    /// Theme when the theme picker opened — Esc restores it (no allocation;
    /// value copy, nothing to free in deinit).
    theme_saved: ?theme.Theme = null,
    vx: vaxis.Vaxis,
    tty: vaxis.Tty,
    tty_buffer: []u8,
    loop: vaxis.Loop(vaxis.Event),

    state: editor.Mode.State,
    buffers: std.ArrayList(Buffer) = .empty,
    current: usize = 0,
    /// Split windows (one per leaf). `current_win` is the focused leaf.
    windows: std.ArrayList(Window) = .empty,
    win_root: ?*WinNode = null,
    current_win: usize = 0,
    /// Monotonic identity source for split windows (see Window.id).
    next_win_id: u64 = 1,
    markdown_frame: ?*const markdown.Layout = null,
    markdown_frame_buf: usize = std.math.maxInt(usize),
    markdown_frame_rev: u64 = 0,
    cell_edit: ?@import("app/table_cell.zig").Edit = null,
    mermaid: @import("app/mermaid.zig").State = .{},
    markdown_images: std.StringHashMap(union(enum) { loaded: vaxis.Image, failed: void }),
    markdown_placed_images: std.ArrayList(u32) = .empty,
    markdown_visible_images: std.ArrayList(u32) = .empty,
    rendered_cursor_row: ?u32 = null,

    // ---- workspaces (Doom-Emacs style; see src/app/workspace.zig) ----
    /// Every workspace (never empty — always ≥1). The slot at `current_ws`
    /// is the CURRENT workspace's moved-from shell (name only); its live
    /// state lives in the `buffers`/`windows`/`win_root`/`current`/
    /// `current_win` fields above. Every other slot holds a complete
    /// workspace state. The startup slot is named "main".
    workspaces: std.ArrayList(Workspace) = .empty,
    current_ws: usize = 0,
    /// <leader>wsr: the cmdline is collecting the new workspace name; Enter
    /// dispatches execWsRename. The cmdline dispatch is wired by the W2/W3
    /// tasks; this flag mirrors pending_rename.
    pending_ws_rename: bool = false,
    in_insert: bool = false,
    quit: bool = false,

    // command line (':') state
    cmdline: std.ArrayList(u8),
    cmd_history: std.ArrayList([]u8),
    cmd_hist_idx: ?usize = null,
    /// Tab-completion cursor for ":e <path>" / command-name cycling. Separate
    /// from cmd_hist_idx: the completers must not clobber the history index
    /// (Up/Down) or vice versa, or a Tab after an Up would jump to a
    /// random history entry.
    cmd_complete_idx: usize = 0,
    /// The cached match list is shared by command and filesystem completion.
    cmd_complete_is_path: bool = false,
    /// What the cmdline collects: an ex command (':') or a buffer search
    /// ('/' forward, '?' backward). Same widget; Enter dispatches differently.
    cmdline_kind: enum { ex, search_fwd, search_bwd } = .ex,
    cmd_register_pending: bool = false,
    search_origin: ?struct {
        workspace: usize,
        win_id: u64,
        buf: usize,
        view: @import("app/view_state.zig").Snapshot,
    } = null,
    /// Last executed search query (owned) and its direction — for n/N.
    last_search: ?[]u8 = null,
    /// `/`/`?` highlights matches until `:noh`; selections still win.
    search_hl_active: bool = false,
    last_search_bwd: bool = false,
    /// Owned Ex command/path matches from the first Tab. Repeated Tabs
    /// cycle the original set; edits, history and mode changes invalidate it.
    cmd_complete_names: std.ArrayList([]const u8) = .empty,
    prev_insert_key: ?vaxis.Key = null,
    msg: ?[]u8 = null, // transient status message (owned)

    /// Bracketed paste (DECSET 2004): pasted bytes arrive as ordinary key
    /// events between paste_start/paste_end markers. They accumulate here
    /// and land as ONE verbatim insert on paste_end — routed through the
    /// typed-input path instead, each pasted '\n' would trigger Enter's
    /// auto-indent (stacking the previous line's indent onto the pasted
    /// line's own) and pasted brackets would auto-pair.
    paste_buf: std.ArrayList(u8) = .empty,
    pasting: bool = false,

    // visual selection
    visual_anchor: ?u32 = null,
    // yank buffer (the unnamed register); every write is mirrored to the
    // system clipboard — see pushSystemClipboard (clipboard.zig)
    yank_buffer: ?[]u8 = null,
    /// Register type (vim regtype): yy/dd/V{y,d} and linewise operator
    /// motions yank LINEWISE — p/P then put whole lines below/above the
    /// cursor line; charwise yanks (yw, vey, …) paste inline after/at the
    /// cursor. nvim's unnamed register behaves exactly this way.
    yank_linewise: bool = false,
    /// Display-cell width of a rectangular register; null for char/linewise.
    yank_block_width: ?u32 = null,
    /// Native clipboard tool probed once at startup (detectClipboardTool):
    /// macOS pbcopy/pbpaste; Linux wl-clipboard → xclip → xsel. .none on
    /// headless/SSH — yanks then reach the system clipboard only through
    /// OSC52, and p/P fall back to the unnamed register alone.
    clip_tool: ClipTool = .none,

    /// 'r' seen; the next plain key is the replacement character (normal
    /// mode), applied `count` times (vim 3rx). Cleared by execAction when
    /// 'r' is pressed / by handleKey.
    pending_replace: ?ReplacePending = null,

    // keyboard macros (vim q/@, registers a-z)
    /// Recorded register contents (owned), freed in deinit. vaxis.Key.text
    /// is transient, so keys are stored as RecordedKey (inline text copy).
    macros: [26]?[]RecordedKey = @splat(null),
    /// Register index (0-25) currently recording into, null when idle.
    macro_rec: ?usize = null,
    /// Keys captured since recording started; moved into macros[i] on stop.
    macro_rec_buf: std.ArrayList(RecordedKey) = .empty,
    /// >0 while handleKey is re-entered by macro playback: suppresses
    /// capture of the replayed keys and bounds @ recursion (macro.zig).
    macro_play_depth: u32 = 0,
    /// Last played register index, for @@.
    macro_last: ?usize = null,

    // easymotion (s / <leader>f) state
    em_active: bool = false,
    /// The 1-char query as UTF-8 bytes (1-2 bytes; may be non-ASCII like
    /// CJK). Kept as bytes because find() matches on bytes, not codepoints.
    em_query: [4]u8 = .{ 0, 0, 0, 0 },
    em_query_len: u8 = 0,
    em_labels: bool = false, // matches computed, labels shown
    em_matches: []editor.easymotion.Match = &.{},

    // multi-cursor (Ctrl+n)
    mc: editor.MultiCursor = undefined,
    mc_active: bool = false,

    // recent files (dashboard)
    recent_files: std.ArrayList([]u8) = .empty,
    recent_sel: usize = 0,

    // LSP: the current buffer's client (null when the filetype has no
    // server / spawn failed — silent degrade). Diagnostics received are
    // stashed here until the M2 diagnostics UI lands.
    lsp_client: ?*lsp.Client = null,
    /// In-flight async attach (ensureLsp); null when idle. Consumed by
    /// finishLspStart in the run loop.
    lsp_starting: ?*LspStartJob = null,
    lsp_diagnostics: std.ArrayList(lsp_types.Diagnostic) = .empty,
    /// Set by lspHandler when publishDiagnostics changed the list: the run
    /// loop must repaint or the gutter marks go stale (a final "all clean"
    /// push that isn't drawn leaves a phantom ✖ until the next keypress).
    diag_dirty: bool = false,

    // file tree (<leader>e)
    filetree_active: bool = false,
    filetree_sel: usize = 0,
    /// Files owns its gg prefix; it never enters the editor motion state.
    filetree_pending_g: bool = false,
    /// Captured creation directory; command input belongs to the Files float.
    pending_filetree_create: ?[]u8 = null,
    /// Scroll-window top for the sidebar: the selection moves freely inside
    /// the window; the window scrolls only when it crosses an edge.
    filetree_top: usize = 0,
    focus: Focus = .buffer,
    // ---- navigator tabs + notes (M2b1, DESIGN §18.8) ----
    /// Active left-navigator tab. Global (the navigator view mode) while the
    /// filetree content/selection remains per workspace.
    navigator_tab: NavigatorTab = .files,
    /// Compact-mode (<90 cols) peek overlay: the icon rail is always the
    /// resting state; selecting an icon opens the 30-cell full navigator
    /// over the editor. Closed by Esc, an outside click, opening a file/note/
    /// agent, or giving the keyboard back to the editor.
    navigator_peek: bool = false,
    /// Cached global markdown note list (project independent). Refreshed on
    /// tab entry/create/save/r only; frames never scan the filesystem.
    notes: NoteStore = .{},
    /// Ctrl-w seen, awaiting the window-motion key (h/l/j/k).
    pending_window: bool = false,
    /// Only an initially clean buffer can become clean again on Insert exit.
    insert_clean_len: ?u32 = null,
    insert_scratch_hash: u64 = 0,
    /// cwd root node; its children are the first level (built on first open).
    /// The root node's `path` now holds the ABSOLUTE directory the tree is
    /// rooted at (its own `project_root` at build time), and every child
    /// path is absolute — so opening a file / expanding a dir works no
    /// matter which directory the tree shows.
    filetree_root: ?*TreeNode = null,
    /// Visible rows (expanded subtree in DFS order), rebuilt whenever the
    /// tree structure changes (open / expand / collapse / locate). The
    /// selection indexes into this list, so it must stay in sync with the
    /// tree — rebuild is the only mutation path.
    filetree_rows: std.ArrayList(FiletreeRow) = .empty,
    /// Absolute project root (owned, no trailing slash) for the current
    /// workspace — the directory the file tree and fuzzy file picker open
    /// from. null = unset → the process cwd. Set in openInBuffer to the
    /// project root of the opened file; per workspace (see Workspace).
    project_root: ?[]u8 = null,

    // fuzzy picker (<leader>sf / <leader>st / <leader>sb / <leader>sr / <leader>sk / <leader>sp)
    picker_mode: enum { files, grep, buffers, recent, keymaps, themes, workspaces } = .files,
    picker_active: bool = false,
    picker_from_home: bool = false,
    home_search_pending: bool = false,
    home_search: ?*@import("app/picker_files.zig").HomeSearch = null,
    home_search_limited: bool = false,
    home_search_fallback: bool = false,
    picker_files: std.ArrayList([]u8) = .empty, // owned paths (relative to picker_root)
    /// Absolute directory `picker_files` was walked for (owned); null = the
    /// process cwd. The cache is global/shared across workspaces (plan §2.1),
    /// so a workspace with a different project root re-walks on open.
    picker_root: ?[]u8 = null,
    picker_input: std.ArrayList(u8) = .empty,
    picker_matches: std.ArrayList(usize) = .empty, // indices into picker_files
    picker_sel: usize = 0,
    /// Scroll-window top for the picker list (same semantics as filetree_top).
    picker_top: usize = 0,
    // grep mode: one result per line from rg
    grep_results: std.ArrayList(GrepResult) = .empty,
    // split preview (grep panel right column, nav-list right column): the
    // selected entry's file content plus its tree-sitter highlighter, rebuilt
    // only when the selection's path changes (never per-frame).
    // preview_text == null means unavailable (>SIZE_LIMIT or read failed) —
    // the panel shows a "preview unavailable" hint.
    preview_path: ?[]u8 = null,
    preview_text: ?[]u8 = null,
    preview_hl: ?syntax.Highlighter = null,

    // M2 diagnostics list overlay (<leader>sd)
    diag_float_active: bool = false,
    diag_float_cursor: u32 = 0,
    diag_float_buf: usize = 0,
    diag_float_window: usize = 0,
    diag_float_scroll: usize = 0,
    diag_list_active: bool = false,
    diag_list_sel: usize = 0,
    diag_list_top: usize = 0,

    // M2 LSP navigation (K / gd / gD / gr / gI / gs): one in-flight request
    // at a time; the response lands in nav_slot and processNav() consumes it.
    nav_slot: ?std.json.Value = null,
    nav_action: NavAction = .none,
    /// Passive hover/signature request slot, separate from explicit
    /// definition/reference navigation so invalidating a float can never
    /// cancel gd/gr.
    passive_slot: ?std.json.Value = null,
    passive_ctx: ?PassiveNavContext = null,
    passive_action: NavAction = .none,
    /// Monotonic invalidation generation for passive hints. Incremented on
    /// every cursor/edit/session/ownership change; a response may only be
    /// installed when its captured epoch still equals this value.
    passive_epoch: u64 = 0,
    /// Incremented only when a passive request is issued. The input guard
    /// uses it to distinguish "this key moved the cursor" from "this key
    /// created the new request at the final cursor".
    passive_request_serial: u64 = 0,
    /// Context that produced the currently displayed float, or null when
    /// nothing is displayed.
    nav_hover_ctx: ?PassiveNavContext = null,
    /// Focus tuple observed after the previous frame; render-time sync turns
    /// any keyboard/mouse/terminal focus transition into one epoch bump, so
    /// focus changes cannot be missed by individual entry points.
    passive_focus_seen: ?PassiveFocus = null,
    /// Insert-session generation (incremented by beginInsertSession).
    insert_session: u64 = 0,
    /// Vim's `curswant` for Insert-mode Up/Down: the byte column the user
    /// aimed at. Short target lines clamp the cursor, but the next vertical
    /// move restores this goal so Up-then-Down returns to the same insertion
    /// point instead of drifting left by the clamp. Cleared by any other key,
    /// insert exit and buffer/window switches.
    insert_goal_col: ?u32 = null,
    /// Owned hover/signature text shown in a floating window (or null).
    nav_hover_text: ?[]u8 = null,
    /// True when `nav_hover_text` is Markdown (MarkupContent kind or legacy
    /// MarkedString language content). False means literal plaintext: the
    /// popup must not interpret fences/backticks/bold markers.
    nav_hover_markdown: bool = false,
    /// Explicit K docs own a scroll viewport; automatic signature hints stay
    /// short and never consume Normal paging keys.
    nav_hover_action: NavAction = .none,
    nav_hover_scroll: u32 = 0,
    nav_hover_visible_rows: u32 = 0,
    nav_hover_scroll_max: u32 = 0,
    /// Owned location list for gr/gI (uri strings owned per item).
    nav_locations: std.ArrayList(lsp_nav.NavLocation) = .empty,
    nav_list_active: bool = false,
    nav_list_sel: usize = 0,
    nav_loc_top: usize = 0,
    /// Float title for the location list (" Outline " / " References " /
    /// " Implementations " — static literal, set by whichever request filled
    /// the list; the list renders in the same floating window as the pickers).
    nav_list_title: []const u8 = " Locations ",
    /// Float geometry for the location list, refreshed every render — the
    /// cursor block (which runs after the overlays) lands the block cursor
    /// on the selected row of the float.
    nav_float_row: u32 = 0,
    nav_float_col: u32 = 0,

    // ---- M3a git (gutter / hunks / blame / lazygit) ----
    navigator_git: @import("app/navigator_git.zig").Monitor = .{},

    /// In-flight async git job (one at a time). See GitJob.
    review: @import("app/git_review.zig").State = .{},
    git_job: ?*GitJob = null,
    /// A status refresh was requested while a job was running: when the
    /// current job completes, spawn another status job (keeps branch/marks
    /// fresh across fast open/save sequences).
    git_refresh_pending: bool = false,
    /// Branch of the current file's repo (owned), null when not a repo.
    git_branch: ?[]u8 = null,
    /// Parsed diff for the current file (owned).
    git_diff: git.FileDiff = .{},
    /// Path the diff/branch were computed for (owned, absolute) — the marks
    /// only render when it still matches the current buffer.
    git_diff_path: ?[]u8 = null,
    /// Parsed blame for the current file (owned).
    git_blame: ?git.Blame = null,
    /// Path the cached blame was computed for (owned, absolute) — the ghost
    /// only renders when it still matches the current buffer.
    git_blame_path: ?[]u8 = null,
    /// Inline blame panel visibility (<leader>tb).
    /// Current-line blame is ON BY DEFAULT (nvim gitsigns current_line_blame
    /// = true): the ghost appears on the cursor line 1s after it settles.
    /// <leader>tb toggles it.
    blame_active: bool = true,
    /// Current-line blame ghost (nvim gitsigns style): the blame of the
    /// cursor line shows as end-of-line dim text, 1s after the cursor
    /// settles (CursorHold). Fields track the hold: the last cursor byte
    /// offset seen by the renderer and when it changed.
    blame_last_cursor: u32 = 0,
    blame_move_ms: i64 = 0,
    /// Cached current-line blame ghost label (see BlameGhostLabel).
    blame_ghost_label: ?BlameGhostLabel = null,
    /// Hunk preview float (<leader>gp); owned patch text.
    git_preview: ?GitPreview = null,
    /// <leader>gp hit while the diff was stale: show the preview when the
    /// status job lands.
    git_preview_pending: bool = false,
    /// A non-status job (blame/apply) requested while another job was
    /// running — re-spawned with these exact params once the current job
    /// finishes (status refreshes use git_refresh_pending instead). Apply
    /// must NOT be dropped: ` hs` pressed while a blame job runs would
    /// otherwise silently do nothing.
    git_queued: ?QueuedGitJob = null,
    /// Live gutter marks: the current buffer's text changed after the last
    /// landed buffer-vs-HEAD diff. While true the marks shown are the last
    /// quiesced state (positionally shifted along by edits — see
    /// FileDiff.shiftInsert/shiftDelete); the run loop re-diffs once the
    /// edit hold expires (git_marks_at).
    git_marks_stale: bool = false,
    /// Monotonic ms DEADLINE: the live-refresh fires once `now` passes this
    /// (set by gitMarksStaleNow: now + typing/discrete hold; expired to now
    /// by gitRefreshSoon on insert-exit). 0 = expired.
    git_marks_at: i64 = 0,
    /// edit_seq at the moment the in-flight status job's buffer snapshot
    /// was taken. A landed status reflects the current text only when no
    /// edit bumped edit_seq after the snapshot — otherwise it stays stale
    /// and the loop refreshes again.
    git_status_spawn_seq: u64 = 0,

    // insert-mode completion (Ctrl+n and auto-suggest on word chars)
    completion_active: bool = false,
    completion_path: bool = false,
    /// End of the existing basename for a path menu opened mid-component.
    completion_path_end: u32 = 0,
    completion_path_cache: @import("editor/path_completion.zig").Cache = .{},
    /// Owned candidate items (text + LSP kind for the menu icon).
    completion_words: std.ArrayList(lsp_nav.CompletionItem) = .empty,
    completion_sel: usize = 0,
    /// Start of the word being typed when the menu opened; Enter replaces
    /// [completion_pos, cursor) with the selected word.
    completion_pos: u32 = 0,
    /// True when the last completion request came from Ctrl+n (vs the
    /// automatic suggest): an empty result then shows a status-bar hint so a
    /// silent "no candidates" doesn't get mistaken for a completed accept
    /// (whose Enter would otherwise insert a newline).
    completion_manual: bool = false,
    /// Set by Ctrl+n and cleared when its response is consumed: while it is
    /// set and no menu is open, Enter must NOT insert a newline (zls can take
    /// many seconds on build.zig) — it shows "completion pending…" instead,
    /// so the completion isn't silently swallowed by an early Enter.
    completion_waiting_enter: bool = false,
    /// LSP textDocument/completion response slot (filled by drain); consumed
    /// by processCompletion. Local word completion is the fallback.
    completion_slot: ?std.json.Value = null,
    /// Asynchronous completionItem/resolve response and the identity it was
    /// requested for. A late result may only update that item in the same
    /// completion session; closing/reopening the menu invalidates it.
    completion_resolve_slot: ?std.json.Value = null,
    completion_resolve_item_id: u64 = 0,
    completion_resolve_session: u64 = 0,
    completion_resolve_generation: u64 = 0,
    completion_resolve_index: usize = 0,
    completion_resolve_seq: u64 = 0,
    completion_resolve_buf: usize = 0,
    completion_resolve_started_ms: i64 = 0,
    /// Monotonic completion session. Incremented when a menu session ends or
    /// a fresh one starts; resolve results from an older session are dropped.
    completion_session: u64 = 0,
    /// A new candidate array invalidates every resolve for the old array,
    /// even if its display fields or semantic identity happen to match.
    completion_generation: u64 = 0,
    /// Buffer index at request time (belt-and-braces against cross-buffer
    /// responses if a close path is missed).
    completion_req_buf: usize = 0,
    /// Full identity captured after the in-flight list request was sent.
    /// processCompletion installs the response only while this still matches
    /// the current context (buffer/window/cursor/edit_seq/insert session/
    /// epoch/focus). Null while no list request is pending.
    completion_req_ctx: ?CompletionContext = null,
    /// Event-boundary generation for completion contexts. Bumped whenever a
    /// key observes a context change and whenever a non-key path switches
    /// buffer/window/focus or closes the menu. A request captured before the
    /// bump can never revive the menu, even after moving away and back.
    completion_epoch: u64 = 0,
    /// Last context observed by the per-key guard (see syncCompletionContext).
    completion_ctx_seen: ?CompletionContext = null,
    /// True once the user explicitly moved the completion selection
    /// (Ctrl+n/Ctrl+p/Up/Down) in this menu session. While false, a refresh
    /// follows the best-ranked candidate (index 0); while true, the selected
    /// semantic identity is preserved instead of jumping back to "best".
    completion_user_navigated: bool = false,
    /// First visible display line of the documentation pane (wrapped rows).
    completion_doc_scroll: u32 = 0,
    /// LSP textDocument/formatting response slot (TextEdit[]).
    format_slot: ?std.json.Value = null,
    /// LSP textDocument/inlayHint response slot.
    inlay_slot: ?std.json.Value = null,
    /// LSP textDocument/documentSymbol response slot (outline list).
    outline_slot: ?std.json.Value = null,
    /// <leader>rn: cmdline is collecting the new name; Enter sends rename.
    pending_rename: bool = false,
    /// Owned inlay hints (line/character + label) rendered dim inline.
    /// Auto-requested for the focused window's visible range whenever the
    /// view scrolls (the request covers a band around the viewport — see
    /// requestInlayHints — so small scrolls render from the stored hints
    /// without asking the server again).
    ///
    /// The hints in the list are homogeneous: they all describe ONE
    /// buffer — the one `inlay_buf` names (requestInlayHints fetches for
    /// the focused window's buffer, and every accepted response REPLACES
    /// the whole list). A window renders them only while it shows that
    /// buffer (`inlay_buf == w.buf`); with two split windows showing
    /// DIFFERENT buffers, the unfocused window must never splice the
    /// focused buffer's hints — fetched at ITS line numbers/byte columns —
    /// into its own text (the "right window inlay hints misaligned"
    /// report). Hints for the other window are simply not loaded: only
    /// the focused window ever requests (single-document LSP client,
    /// same "current buffer only" model as diagnostics).
    inlay_hints: std.ArrayList(InlayHint) = .empty,
    /// buffers.items index of the buffer `inlay_hints` belongs to (the
    /// buffer the LAST ACCEPTED inlayHint response was fetched for). null
    /// while the list is empty (never requested, or invalidated by a
    /// buffer/window switch). lineHints' per-line filter is keyed on
    /// `line` alone, so this tag is what stops hints fetched for buffer A
    /// from rendering over buffer B's text at the same line numbers.
    inlay_buf: ?usize = null,
    /// Line range [inlay_view_top, inlay_view_end) covered by the LAST
    /// sent inlayHint request (its response only carries hints inside the
    /// requested range). The run loop re-requests when the focused
    /// viewport leaves this band. null until the first request.
    inlay_view_top: ?u32 = null,
    inlay_view_end: ?u32 = null,
    /// True while an inlayHint request is in flight (sent, response not
    /// yet consumed). The run loop skips the auto-refresh while true:
    /// fast scrolling must not pile superseded requests into the server
    /// queue (each would be computed and dropped) — the response to the
    /// newest band is enough, and the band check re-requests when it
    /// arrives while the viewport has moved outside the band.
    inlay_inflight: bool = false,
    /// buffers.items index of the buffer the LAST SENT inlayHint request
    /// targeted (== self.current when requestInlayHints ran). processInlay
    /// accepts a response only when this still names the CURRENT buffer:
    /// a buffer/window switch mid-flight must not install the previous
    /// buffer's hints (invalidateInlayHints cleared the list on the
    /// switch, and the re-request for the newly focused buffer has not
    /// landed yet). Left stale on purpose — invalidate does NOT clear it,
    /// or a response that raced a switch-then-switch-back could not be
    /// matched against the buffer it was fetched for.
    inlay_req_buf: ?usize = null,
    /// Scope-highlight animation state (null when idle / no scope). Restarted
    /// whenever the focused window's scope block changes; see ScopeAnim.
    scope_anim: ?ScopeAnim = null,
    /// True while the run loop is in the 1ms poll slice (scope animation,
    /// blame hold, or an open embedded terminal). Cleared the moment the
    /// loop switches back to blocking pollEvent; the run loop forces one
    /// render on that transition so the final state (ghost appearing as the
    /// CursorHold expires, animation's last spread) is never skipped.
    poll_mode_active: bool = false,
    /// Monotonic ms captured once at the start of the current render. Every
    /// animated element in that frame reads the same timestamp, so a dot and
    /// its status label pulse in phase and a unit test can reason about one
    /// frame at a time.
    frame_now_ms: i64 = 0,
    /// Changes badge flash (§18.12): a short pulse after the pending count
    /// changes. The start is a hard deadline the run loop can query; 0 means
    /// "never flashed". `review_flash_count` is the count observed last
    /// frame, initialized on the first AI frame.
    review_flash_start_ms: i64 = 0,
    review_flash_count: usize = 0,
    review_flash_seen: bool = false,
    /// Cached scopeAt result for the last rendered (window, buffer, cursor,
    /// revision) — recomputed only when the tree or the cursor byte changed.
    scope_cache: ?ScopeCache = null,
    /// Set when the inlay data no longer matches the document (after an
    /// insert session ends) until a fresh response arrives: renderers hide
    /// stale hints instead of drawing them at shifted, wrong columns, and
    /// the exit frame never flashes a "hints vanish → reappear" pair.
    inlay_stale: bool = false,
    /// Monotonic edit counter: bumped by every text edit. LSP responses that
    /// arrive after newer edits (fast typing) are discarded as stale, and
    /// inlay hints are re-requested only when the text is quiescent — this is
    /// what keeps insert mode from flickering on every keystroke.
    edit_seq: u64 = 0,
    /// edit_seq at the moment the in-flight inlayHint request was sent.
    inlay_req_seq: u64 = 0,
    /// edit_seq at the moment the in-flight completion request was sent.
    completion_req_seq: u64 = 0,
    /// Identity and revision of the document that requested formatting or
    /// rename. Switching focus never changes the response's target.
    format_request: ?@import("lsp/workspace_edit.zig").Request = null,

    /// Per-frame memo for screenCellCol: the same (line, byte_pos) query
    /// recurs several times a frame (status bar, cursor block, completion
    /// menu, ghost text). Invalidated at the top of render().
    cell_col_memo: struct { line: u32 = 0, pos: u32 = 0, col: u32 = 0, valid: bool = false } = .{},

    // ---- M3b embedded terminal (<M-r> float / <M-w> bottom / <M-e> right) ----
    /// Embedded terminal session; TermPane is void on non-Linux (vaxis PTY
    /// backend), making this field ?void there. The vaxis widget's reader
    /// thread holds a *Terminal for its whole life, so the pane lives at a
    /// stable address — a plain App field, never a reallocating list.
    term_pane: ?TermPane = null,

    // ---- M1 AI chat (<leader>a) ----
    /// Session-wide chat state (panel visibility, conversation, stream
    /// status). Not per workspace: the thread survives panel close and
    /// workspace switches.
    ai: app_ai.Session = .{},
    /// M2b2 inline assistant: prompt, dedicated stream client, pending diff.
    inline_edit: app_inline.Session = .{},
    /// M3b1 staged agent edits: one pending diff, thread-scoped.
    agent_edit: app_agent_edit.Session = .{},
    /// M3b3 staged `terminal` approval + running job (session-wide, one).

    // ---- M2.6a keyboard hints (<leader>j) ----
    /// Modal target-selection state (DESIGN.md §19). Pure value: fixed
    /// target array, no allocation, no deinit. Inactive frames only pay one
    /// boolean test (`collecting`).
    hints: app_hints.State = .{},

    // ---- feat/mouse: hit-test registry (no allocation) ----
    /// Mouse support target registry + lifecycle flag. Collection reuses the
    /// hint target rectangles on every frame while mouse reporting is enabled;
    /// labels are still drawn only in hint mode. See src/app/mouse_ui.zig.
    mouse: app_mouse.State = .{},

    /// The active buffer (the focused window's buffer; per-buffer document
    /// state lives here, per-window cursor/viewport in `windows`).
    pub fn cur(self: *App) *Buffer {
        return &self.buffers.items[self.windows.items[self.current_win].buf];
    }

    /// True while the editor buffer owns the keyboard: the navigator, the AI
    /// rail's prompt/thread list and a focused embedded terminal all take
    /// precedence. Emphasis that marks "the active editing scope" yields
    /// while another surface owns input; input routing itself is unchanged.
    pub fn editorOwnsKeys(self: *App) bool {
        if (self.focus != .buffer) return false;
        if (self.ai.focus != .editor) return false;
        if (term.supported) if (self.term_pane) |pane| if (pane.focused) return false;
        return true;
    }

    /// Monotonic milliseconds since boot for animation timing. Never used as
    /// a wall-clock/date; a clock adjustment merely shifts a phase (the pure
    /// helpers wrap negative values safely).
    pub fn nowMs(self: *App) i64 {
        return @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .awake).nanoseconds, std.time.ns_per_ms));
    }

    /// The focused window's cursor (byte offset in its buffer).
    pub fn curCursor(self: *App) *u32 {
        return &self.windows.items[self.current_win].cursor;
    }

    /// Issue #10 demo: is the opt-in unified focus frame active? Off by
    /// default; also silently off on terminals too small to pay for the
    /// 1-row/2-column border without squeezing the reading surface.
    ///
    /// The 40-column boundary is EXCLUSIVE on purpose: 40 columns is the
    /// existing compact-navigator fallback, and the demo must not make the
    /// already-narrowest supported layout narrower. The same guard backs all
    /// four insets, so layout, rendering and mouse targets switch together.
    pub fn focusFrameActive(self: *App) bool {
        if (!self.demo_focus_frame) return false;
        const win = self.vx.window();
        return win.width > 40 and win.height >= 10;
    }

    pub fn frameInset(self: *App) u32 {
        return @intFromBool(self.focusFrameActive());
    }

    /// The focused window's viewport top (first visible line).
    pub fn curViewTop(self: *App) *u32 {
        return &self.windows.items[self.current_win].view_top;
    }

    /// Allocate the stable identity of a new split window.
    pub fn newWindowId(self: *App) u64 {
        const id = self.next_win_id;
        self.next_win_id +%= 1;
        if (self.next_win_id == 0) self.next_win_id = 1; // skip a wrapped id
        return id;
    }

    /// Remember `w`'s cursor/viewport for the buffer it currently shows.
    /// Best-effort: losing a saved position is not worth failing a switch.
    pub fn saveWindowView(self: *App, w: *Window) void {
        const buf = &self.buffers.items[w.buf];
        buf.views.save(self.alloc, w.id, .{
            .cursor = w.cursor,
            .view_top = w.view_top,
            .view_wrap = w.view_wrap,
            .view_pinned = w.view_pinned,
        }) catch {};
    }

    /// Install `w`'s saved position for the buffer it now shows, validated
    /// against the current document. A window that has never shown this
    /// buffer starts at the top — never at the previous buffer's cursor
    /// clamped to the new document length.
    pub fn restoreWindowView(self: *App, w: *Window) void {
        const buf = &self.buffers.items[w.buf];
        const snap = if (buf.views.get(w.id)) |s| app_view.clamp(&buf.pt, s) else app_view.Snapshot{};
        w.cursor = snap.cursor;
        w.view_top = snap.view_top;
        w.view_wrap = snap.view_wrap;
        w.view_pinned = snap.view_pinned;
        // Fold state is per buffer and may have changed (or been dropped)
        // while another document was shown: a hidden body is not a legal
        // cursor/viewport line.
        w.cursor = foldSnapPos(buf, w.cursor);
        if (foldCovering(buf, w.view_top)) |f| w.view_top = f.start;
    }

    /// Height (in text rows) of the focused window's leaf rect. Runs the same
    /// layout math as render() so H/M/L and zz/zt/zb agree with what's on
    /// screen, including splits.
    pub fn focusedWinHeight(self: *App) u32 {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const win = self.vx.window();
        const height: u32 = win.height;
        if (height <= status_row_count) return 1;
        const a = arena.allocator();
        const content_rows = self.editorContentRows(a);
        const layout = self.layoutWindows(a, self.editorContentTop(a), content_rows, self.contentCol(), self.editorAreaWidth()) catch return content_rows;
        for (layout.leaves) |leaf| {
            if (leaf.win == self.current_win) return leaf.height;
        }
        return content_rows;
    }

    /// Width (in cells) of the focused window's TEXT area: the leaf width
    /// minus the relative-number gutter — the soft-wrap width. Same layout
    /// math as focusedWinHeight so H/M/L and zz/zt/zb count wrapped rows
    /// the way the renderer draws them.
    pub fn focusedContentWidth(self: *App) u32 {
        const count = self.cur().pt.lineCountUpperBound();
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const win = self.vx.window();
        const height: u32 = win.height;
        if (height <= status_row_count) return @max(win.width -| self.gutterWidthFor(count, win.width), 1);
        const a = arena.allocator();
        const content_rows = self.editorContentRows(a);
        const layout = self.layoutWindows(a, self.editorContentTop(a), content_rows, self.contentCol(), self.editorAreaWidth()) catch return @max(self.editorAreaWidth() -| self.gutterWidthFor(count, self.editorAreaWidth()), 1);
        for (layout.leaves) |leaf| {
            if (leaf.win == self.current_win) return @max(leaf.width -| self.gutterWidthFor(count, leaf.width), 1);
        }
        return @max(self.editorAreaWidth() -| self.gutterWidthFor(count, self.editorAreaWidth()), 1);
    }

    /// H/M/L: resolve a viewport motion to a document LINE using the focused
    /// window's view_top and height (the pure motion layer knows neither).
    /// Returns null for non-viewport motions. The count is ignored, like
    //  first_line/last_line (vim's {count}H targeting is out of scope).
    pub fn viewMotionTargetLine(self: *App, motion: editor.Motion.Motion) ?u32 {
        const w = &self.windows.items[self.current_win];
        const buf = &self.buffers.items[w.buf];
        if (motion != .view_top_line and motion != .view_middle_line and motion != .view_bottom_line) return null;
        const height = self.focusedWinHeight();
        const top = buf.pt.clampLine(w.view_top);
        const line_count = if (buf.folds.items.len == 0) buf.pt.clampLine(top +| height) + 1 else buf.pt.lineCount();
        // walk VISIBLE lines from the top, counting soft-WRAPPED rows: a
        // closed fold is one screen row and a long line is several, so
        // M/L can't be top + height (they'd overshoot past hidden lines
        // and wrapped rows alike)
        const steps: u32 = switch (motion) {
            .view_top_line => return top,
            .view_middle_line => (height -| 1) / 2,
            .view_bottom_line => height -| 1,
            else => return null,
        };
        const win = self.vx.window();
        const cw = self.focusedContentWidth();
        var line = top;
        var rows: u32 = 0;
        while (rows < steps and line + 1 < line_count) {
            line = foldNextLine(buf, line);
            rows += self.lineDisplayRows(win, buf, w.buf, line, cw);
        }
        return @min(line, line_count - 1);
    }

    /// zz/zt/zb: scroll so the cursor line sits at the middle/top/bottom of
    /// the focused window; the cursor itself does not move. Row counts are
    /// wrap-aware (a long line is several screen rows); the render loop's
    /// ensure-visible logic corrects any residual overscroll.
    pub fn scrollCursorTo(self: *App, where: enum { top, center, bottom }) void {
        const w = &self.windows.items[self.current_win];
        const buf = &self.buffers.items[w.buf];
        const line_count = buf.pt.lineCount();
        const height = self.focusedWinHeight();
        const cursor_line = buf.pt.lineOf(w.cursor);
        var top: u32 = cursor_line;
        if (where != .top) {
            // walk back until the rows above the cursor fill the budget
            const budget: u32 = if (where == .center) height / 2 else height -| 1;
            const win = self.vx.window();
            const cw = self.focusedContentWidth();
            var rows: u32 = 0;
            while (top > 0 and rows < budget) {
                const prev = foldPrevLine(buf, top);
                rows += self.lineDisplayRows(win, buf, w.buf, prev, cw);
                top = prev;
            }
        }
        w.view_top = @min(top, line_count -| 1);
        // pin the view: explicit scrolls may legitimately leave "~" filler
        // rows below EOF (zz near the file end still centers the cursor
        // line), so the render loop's pull-up must not undo them. The pin
        // survives cursor movement inside the viewport; the render loop
        // clears it only when the cursor forces the view to scroll.
        w.view_pinned = true;
    }

    // ---- folds (za/zo/zc/zR/zM; detection lives in editor/fold.zig) ----
    //
    // A buffer's `folds` list holds the CLOSED ranges, sorted by start.
    // j/k treat a closed fold as one line; every other motion that lands
    // inside a hidden body snaps to the fold's header line (the cursor must
    // never rest on a hidden line). Rendering draws the header plus a dim
    // "… N lines" marker and skips the body.

    /// The closed fold whose header is `line`, if any.
    pub fn foldAt(buf: *const Buffer, line: u32) ?editor.fold.Range {
        for (buf.folds.items) |f| {
            if (f.range.start == line) return f.range;
        }
        return null;
    }

    /// The outermost closed fold whose hidden body contains `line`
    /// (start < line <= end), if any.
    pub fn foldCovering(buf: *const Buffer, line: u32) ?editor.fold.Range {
        var best: ?editor.fold.Range = null;
        for (buf.folds.items) |f| {
            if (line > f.range.start and line <= f.range.end) {
                if (best == null or f.range.start < best.?.start) best = f.range;
            }
        }
        return best;
    }

    /// Next visible line after `line`: a closed fold's whole body counts as
    /// part of its header row, so iteration jumps from header to end + 1.
    pub fn foldNextLine(buf: *const Buffer, line: u32) u32 {
        if (foldAt(buf, line)) |f| return f.end + 1;
        return line + 1;
    }

    /// Previous visible line before `line`; lands on a fold's header, never
    /// inside a hidden body.
    pub fn foldPrevLine(buf: *const Buffer, line: u32) u32 {
        if (line == 0) return 0;
        var l = line - 1;
        if (foldCovering(buf, l)) |f| l = f.start;
        return l;
    }

    /// Snap `pos` out of a closed fold's hidden body onto the header line
    /// (keeping the column); no-op when the line is visible.
    pub fn foldSnapPos(buf: *const Buffer, pos: u32) u32 {
        const line = buf.pt.lineOf(pos);
        const f = foldCovering(buf, line) orelse return pos;
        return editor.Motion.toLineKeepCol(&buf.pt, pos, f.start);
    }

    /// za/zo/zc/zR/zM. The fold set is per-buffer (shared between splits);
    /// `range`/detection is indent-based via editor.fold.
    pub fn execFold(self: *App, action: editor.KeyEvent.ActionId) !void {
        const buf = self.cur();
        switch (action) {
            .fold_open_all => buf.folds.clearRetainingCapacity(),
            .fold_close_all => {
                buf.folds.clearRetainingCapacity();
                const ranges = try editor.fold.allRanges(&buf.pt, self.alloc);
                defer self.alloc.free(ranges);
                // close outermost folds only: a nested range's body is
                // already hidden by its parent, and keeping nested entries
                // would make zR → re-zM behaviour surprising; one entry per
                // hidden screen region is enough
                for (ranges) |r| {
                    const covered = blk: {
                        for (buf.folds.items) |f| {
                            if (r.start > f.range.start and r.end <= f.range.end) break :blk true;
                        }
                        break :blk false;
                    };
                    if (!covered) try buf.folds.append(self.alloc, editor.fold.Closed.init(&buf.pt, r));
                }
                self.snapCursorOutOfFold();
            },
            .fold_toggle, .fold_open, .fold_close => {
                const line = buf.pt.lineOf(self.curCursor().*);
                // the innermost foldable range containing the cursor line
                const target = try editor.fold.innermostContaining(&buf.pt, self.alloc, line);
                if (target == null) {
                    // not an error — zc/za on a non-foldable line is a no-op
                    try self.setMsg(try self.alloc.dupe(u8, "该行没有可折叠的区域"));
                    return;
                }
                // is any closed fold covering the cursor line (or starting
                // exactly at it)? za/zo open the innermost such fold;
                // otherwise (zc, or za on an open fold) close `target`.
                var closed_hit: ?usize = null;
                for (buf.folds.items, 0..) |f, i| {
                    if (line >= f.range.start and line <= f.range.end) {
                        if (closed_hit == null or f.range.start > buf.folds.items[closed_hit.?].range.start) closed_hit = i;
                    }
                }
                const want_open = action == .fold_open or (action == .fold_toggle and closed_hit != null);
                if (want_open) {
                    const i = closed_hit orelse return; // zo/za on an open fold: no-op
                    _ = buf.folds.orderedRemove(i);
                } else {
                    // zc on an already-closed inner fold walks out to the
                    // enclosing open one; everything closed → no-op
                    var r = target.?;
                    while (true) {
                        const already = blk: {
                            for (buf.folds.items) |f| {
                                if (f.range.start == r.start) break :blk true;
                            }
                            break :blk false;
                        };
                        if (!already) break;
                        if (r.start == 0) return; // no enclosing line possible
                        const outer = try editor.fold.innermostContaining(&buf.pt, self.alloc, r.start - 1);
                        if (outer == null) return;
                        r = outer.?;
                    }
                    try buf.folds.append(self.alloc, editor.fold.Closed.init(&buf.pt, r));
                    std.mem.sort(editor.fold.Closed, buf.folds.items, {}, struct {
                        fn lt(_: void, x: editor.fold.Closed, y: editor.fold.Closed) bool {
                            return x.range.start < y.range.start;
                        }
                    }.lt);
                    self.snapCursorOutOfFold();
                }
            },
            else => unreachable,
        }
    }

    /// After a fold closes, the focused window's cursor may sit inside the
    /// hidden body — move it to the fold header (vim does the same).
    pub fn snapCursorOutOfFold(self: *App) void {
        const w = &self.windows.items[self.current_win];
        const buf = &self.buffers.items[w.buf];
        w.cursor = foldSnapPos(buf, w.cursor);
    }

    /// Free a window tree (recursive).
    pub fn freeWinTree(self: *App, node: *WinNode) void {
        switch (node.*) {
            .leaf => self.alloc.destroy(node),
            .split => |*s| {
                self.freeWinTree(s.a);
                self.freeWinTree(s.b);
                self.alloc.destroy(node);
            },
        }
    }

    /// Debug invariant: every window index appears exactly once as a leaf and
    /// all leaves are in range. Call after any tree mutation.
    pub fn winTreeSanity(self: *App) void {
        const root = self.win_root orelse return;
        var count: usize = 0;
        var stack: [128]*WinNode = undefined;
        var sp: usize = 0;
        stack[sp] = root;
        sp += 1;
        var seen = std.AutoHashMap(usize, void).init(self.alloc);
        defer seen.deinit();
        while (sp > 0) {
            sp -= 1;
            const n = stack[sp];
            switch (n.*) {
                .leaf => |i| {
                    count += 1;
                    if (i >= self.windows.items.len) std.debug.panic("leaf {d} out of range (windows {d})", .{ i, self.windows.items.len });
                    if (seen.contains(i)) std.debug.panic("duplicate leaf {d}", .{i});
                    seen.put(i, {}) catch {};
                },
                .split => |*s| {
                    if (sp + 2 >= stack.len) std.debug.panic("window tree too deep", .{});
                    stack[sp] = s.a;
                    sp += 1;
                    stack[sp] = s.b;
                    sp += 1;
                },
            }
        }
        if (count != self.windows.items.len) std.debug.panic("tree leaves {d} != windows {d}", .{ count, self.windows.items.len });
    }

    // ---- split windows (:vs / :sp / :q / Ctrl-w) ----

    /// Split the focused window in `dir`; the new window shows the same
    /// buffer with a copy of the current cursor/viewport and takes focus
    /// (vim: the split command focuses the new window).
    pub fn splitWindow(self: *App, dir: SplitDir) !void {
        const cur_win = self.current_win;
        const src = self.windows.items[cur_win];
        try self.windows.append(self.alloc, .{
            .id = self.newWindowId(),
            .buf = src.buf,
            .cursor = src.cursor,
            .view_top = src.view_top,
            .view_wrap = src.view_wrap,
            .view_pinned = src.view_pinned,
        });
        const new_idx: usize = self.windows.items.len - 1;
        // the new pane (which takes focus) is the last to SHOW the shared
        // buffer, so the buffer's tab belongs to the new pane's zone (split
        // tab bar: each buffer's tab appears exactly once, in the pane that
        // last displayed it)
        self.buffers.items[self.windows.items[new_idx].buf].last_win = new_idx;
        const root = self.win_root orelse return;
        try self.replaceLeaf(root, cur_win, dir, new_idx);
        self.current_win = new_idx;
        self.winTreeSanity();
    }

    /// Replace the leaf `leaf_idx` under `node` with a split of it and a new
    /// leaf `new_idx` (recursive; the leaf must exist).
    pub fn replaceLeaf(self: *App, node: *WinNode, leaf_idx: usize, dir: SplitDir, new_idx: usize) !void {
        switch (node.*) {
            .leaf => |i| {
                if (i == leaf_idx) {
                    const a = try self.alloc.create(WinNode);
                    errdefer self.alloc.destroy(a);
                    a.* = .{ .leaf = leaf_idx };
                    const b = try self.alloc.create(WinNode);
                    b.* = .{ .leaf = new_idx };
                    node.* = .{ .split = .{ .dir = dir, .a = a, .b = b } };
                }
            },
            .split => |*s| {
                try self.replaceLeaf(s.a, leaf_idx, dir, new_idx);
                try self.replaceLeaf(s.b, leaf_idx, dir, new_idx);
            },
        }
    }

    /// Remove the leaf `leaf_idx` from the tree rooted at `root`. Returns the
    /// replacement subtree for `root` (a promoted sibling when the removed
    /// leaf was a direct child), freeing the removed leaf and split nodes.
    /// A lone root leaf is never passed here (single window goes through
    /// closeSingleWindow).
    pub fn removeWindow(self: *App, root: *WinNode, leaf_idx: usize) ?*WinNode {
        switch (root.*) {
            .leaf => |i| {
                // The removed leaf itself: free it (the caller promotes a
                // sibling). Only reachable for a non-root leaf; a matching
                // root leaf means single-window, handled before this call.
                if (i == leaf_idx) {
                    self.alloc.destroy(root);
                    return null;
                }
                return root;
            },
            .split => |*s| {
                if (self.removeWindow(s.a, leaf_idx)) |na| {
                    s.a = na;
                } else {
                    // s.a (a matching leaf) was freed by the recursion; its
                    // sibling takes this split's place
                    const promoted = s.b;
                    self.alloc.destroy(root);
                    return promoted;
                }
                if (self.removeWindow(s.b, leaf_idx)) |nb| {
                    s.b = nb;
                    return root;
                } else {
                    const promoted = s.a;
                    self.alloc.destroy(root);
                    return promoted;
                }
            },
        }
    }

    /// The leftmost leaf index in the tree (a valid focus target).
    pub fn firstLeaf(self: *App, node: *WinNode) usize {
        return switch (node.*) {
            .leaf => |i| i,
            .split => |s| self.firstLeaf(s.a),
        };
    }

    /// After removing a window, decrement every leaf index above `removed`
    /// (the windows list was shifted down by one).
    pub fn adjustLeafIndices(self: *App, node: *WinNode, removed: usize) void {
        switch (node.*) {
            .leaf => |*i| {
                if (i.* > removed) i.* -= 1;
            },
            .split => |*s| {
                self.adjustLeafIndices(s.a, removed);
                self.adjustLeafIndices(s.b, removed);
            },
        }
    }

    /// One leaf window's screen rectangle (content area coordinates).
    pub const LeafRect = struct {
        win: usize,
        row: u32,
        col: u32,
        height: u32,
        width: u32,
        /// Header cells are owned by this pane, immediately above its body.
        header_rows: u32 = 0,
    };

    /// One window separator line (vim statusline semantics): the boundary
    /// between two panes, owning cells excluded from both leaf rectangles.
    /// Horizontal splits get a full "─" row at `row`; vertical
    /// splits a "│" column at `col`. `len` is the extent in the separator's
    /// own direction (cells). `active` marks the separators adjacent to the
    /// focused window (the path from the root to the current leaf), drawn
    /// bright; the rest are dim.
    pub const SepRect = struct {
        row: u32,
        col: u32,
        len: u32,
        horizontal: bool,
        active: bool,
    };

    /// true when leaf `leaf` lives anywhere inside `node`'s subtree.
    pub fn subTreeHasLeaf(self: *App, node: *WinNode, leaf: usize) bool {
        return switch (node.*) {
            .leaf => |i| i == leaf,
            .split => |s| self.subTreeHasLeaf(s.a, leaf) or self.subTreeHasLeaf(s.b, leaf),
        };
    }

    /// Compute each leaf window's rectangle from the split tree, plus the
    /// separator lines between the panes (one per split node).
    pub fn layoutWindows(self: *App, a: std.mem.Allocator, content_top: u32, content_rows: u32, content_col: u32, total_width: u32) !struct { leaves: []LeafRect, seps: []SepRect } {
        var leaves = std.ArrayList(LeafRect).empty;
        var seps = std.ArrayList(SepRect).empty;
        const root = self.win_root orelse return .{ .leaves = &.{}, .seps = &.{} };
        try self.layoutNode(a, root, .{
            .win = 0,
            .row = content_top,
            .col = content_col,
            .height = content_rows,
            .width = total_width,
        }, &leaves, &seps);
        for (leaves.items) |*leaf| {
            const chrome_rows = split_layout.headerRows(leaf.height, leaf.width);
            leaf.row += chrome_rows;
            leaf.height -= chrome_rows;
            leaf.header_rows = chrome_rows;
        }
        return .{ .leaves = try leaves.toOwnedSlice(a), .seps = try seps.toOwnedSlice(a) };
    }

    pub fn layoutNode(self: *App, a: std.mem.Allocator, node: *WinNode, rect: LeafRect, out: *std.ArrayList(LeafRect), seps: *std.ArrayList(SepRect)) !void {
        switch (node.*) {
            .leaf => |i| try out.append(a, .{ .win = i, .row = rect.row, .col = rect.col, .height = rect.height, .width = rect.width }),
            .split => |*s| switch (s.dir) {
                .horizontal => {
                    const axis = split_layout.divide(rect.height);
                    const h1 = axis.first;
                    if (axis.separator > 0) try seps.append(a, .{
                        .row = rect.row + h1,
                        .col = rect.col,
                        .len = rect.width,
                        .horizontal = true,
                        .active = self.subTreeHasLeaf(node, self.current_win),
                    });
                    try self.layoutNode(a, s.a, .{ .win = 0, .row = rect.row, .col = rect.col, .height = h1, .width = rect.width }, out, seps);
                    try self.layoutNode(a, s.b, .{ .win = 0, .row = rect.row + h1 + axis.separator, .col = rect.col, .height = axis.second, .width = rect.width }, out, seps);
                },
                .vertical => {
                    const axis = split_layout.divide(rect.width);
                    const w1 = axis.first;
                    if (axis.separator > 0) try seps.append(a, .{
                        .row = rect.row,
                        .col = rect.col + w1,
                        .len = rect.height,
                        .horizontal = false,
                        .active = self.subTreeHasLeaf(node, self.current_win),
                    });
                    try self.layoutNode(a, s.a, .{ .win = 0, .row = rect.row, .col = rect.col, .height = rect.height, .width = w1 }, out, seps);
                    try self.layoutNode(a, s.b, .{ .win = 0, .row = rect.row, .col = rect.col + w1 + axis.separator, .height = rect.height, .width = axis.second }, out, seps);
                },
            },
        }
    }

    /// :q — close the focused window. With several windows the tree loses one
    /// leaf and focus moves to its neighbor; with one window the buffer is
    /// closed (next buffer takes over, or the app quits when it was the last).
    pub fn closeWindow(self: *App) void {
        if (self.windows.items.len <= 1) {
            self.closeSingleWindow();
            return;
        }
        const cur_win = self.current_win;
        const root = self.win_root orelse return;
        // The removed window is gone for good; its saved positions in every
        // buffer are unreachable state (ids are never reused).
        for (self.buffers.items) |*buf| buf.views.removeWindow(self.windows.items[cur_win].id);
        const new_root = self.removeWindow(root, cur_win) orelse unreachable; // ≥2 windows: never the root itself
        self.win_root = new_root;
        _ = self.windows.orderedRemove(cur_win);
        self.adjustLeafIndices(self.win_root.?, cur_win);
        self.current_win = self.firstLeaf(self.win_root.?);
        self.winTreeSanity();
        // tab ownership tracks the window indices: the removed window's
        // buffers re-home to the surviving leftmost pane (unless another
        // window shows them), indices above shift down, and a displayed
        // buffer always owns its displaying pane
        const home = self.current_win;
        for (self.buffers.items) |*buf| {
            if (buf.last_win == cur_win) {
                buf.last_win = home;
            } else if (buf.last_win > cur_win) {
                buf.last_win -= 1;
            }
        }
        for (self.windows.items, 0..) |w, wi| {
            self.buffers.items[w.buf].last_win = wi;
        }
        // sync the current buffer/highlighter (and LSP client) with the
        // surviving window — same activation as Ctrl-w focus switches
        self.switchWindowTo(self.current_win);
    }

    /// Last-window :q — vim behavior: closing the last window quits the
    /// editor (all buffers end together). Multi-window :q only closes the
    /// focused window (closeWindow's other branch).
    pub fn closeSingleWindow(self: *App) void {
        @import("app/buffers.zig").requestQuit(self, false);
    }

    /// Make window `i` the focused one, syncing the current buffer and the
    /// highlighter (vim: the focused window's buffer is "the" current buffer).
    /// When the window shows a buffer other than the previously current one,
    /// the FULL per-buffer activation runs — the same set switchTo applies:
    /// LSP client retarget (ensureLsp), inlay/diagnostic/hover invalidation,
    /// git status refresh. Without it the single LSP client stays attached to
    /// the previous window's document after a Ctrl-w switch: didChange edits
    /// and lsp_synced_rev bookkeeping would target the wrong file, and the
    /// newly focused buffer's diagnostics/hints/hover would silently go
    /// stale or missing (its server copy never sees the edits).
    pub fn switchWindowTo(self: *App, i: usize) void {
        const b = self.windows.items[i].buf;
        const changed = b != self.current;
        self.current_win = i;
        if (changed) {
            self.current = b;
            self.ensureLsp();
            // the newly focused window's cursor/viewport already belong to
            // this buffer (it has been showing it) — nothing to clamp
            self.invalidateInlayHints();
            self.clearDiagnostics();
            self.clearHover();
            self.nav_list_active = false;
            self.freeGrepPreview();
            self.closeCompletion();
            self.closeGitPreview();
            self.scheduleGitStatus();
        }
        self.visual_anchor = null;
        self.in_insert = false;
        self.state.mode = .normal;
    }

    /// Direction for window navigation / buffer moves (Ctrl-w hjkl family).
    pub const WinDir = enum { left, right, up, down };

    /// The leaf window geometrically in `dir` from the focused one (nearest,
    /// preferring windows that overlap the current one — vim's Ctrl-w hjkl
    /// targeting). null when there is no window that way (or only one).
    pub fn neighborWindow(self: *App, dir: WinDir) ?usize {
        if (self.windows.items.len <= 1) return null;
        const height: u32 = self.vx.window().height;
        if (height <= status_row_count) return null;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const content_rows = self.editorContentRows(a);
        const layout = self.layoutWindows(a, self.editorContentTop(a), content_rows, self.contentCol(), self.editorAreaWidth()) catch return null;
        const leaves = layout.leaves;
        var cur_rect: ?LeafRect = null;
        for (leaves) |lr| {
            if (lr.win == self.current_win) {
                cur_rect = lr;
                break;
            }
        }
        const cr = cur_rect orelse return null;
        var best: ?usize = null;
        var best_score: i64 = std.math.maxInt(i64);
        for (leaves) |lr| {
            if (lr.win == self.current_win) continue;
            // Invisible leaves have no focusable cells. In particular,
            // several zero-width siblings share an edge and would trap
            // directional navigation bouncing between those siblings.
            if (lr.width == 0 or lr.height == 0) continue;
            const in_dir = switch (dir) {
                .left => lr.col + lr.width <= cr.col,
                .right => lr.col >= cr.col + cr.width,
                .up => lr.row + lr.height <= cr.row,
                .down => lr.row >= cr.row + cr.height,
            };
            if (!in_dir) continue;
            const dx = @as(i64, @intCast(lr.col + lr.width / 2)) - @as(i64, @intCast(cr.col + cr.width / 2));
            const dy = @as(i64, @intCast(lr.row + lr.height / 2)) - @as(i64, @intCast(cr.row + cr.height / 2));
            const adx: i64 = if (dx < 0) -dx else dx;
            const ady: i64 = if (dy < 0) -dy else dy;
            const score: i64 = switch (dir) {
                .left, .right => adx * 2 + ady,
                .up, .down => ady * 2 + adx,
            };
            if (score < best_score) {
                best_score = score;
                best = lr.win;
            }
        }
        return best;
    }

    /// Ctrl-w hjkl: move focus to the leaf window geometrically in `dir`.
    pub fn navigateWindow(self: *App, dir: WinDir) void {
        if (self.neighborWindow(dir)) |b| self.switchWindowTo(b);
    }

    /// <leader>bh / <leader>bl — move the current buffer to the window on the
    /// left/right (vertical splits): the neighbor window adopts the buffer;
    /// the current window falls back to the next buffer in the list, or
    /// closes when the moved buffer was the last one (nothing left to show).
    pub fn moveBufferToWindow(self: *App, dir: WinDir) void {
        const target = self.neighborWindow(dir) orelse return;
        const moved = self.windows.items[self.current_win].buf;
        // the neighbor adopts the moved buffer (its old buffer stays open in
        // the list); its cursor is clamped to the new text
        self.windows.items[target].buf = moved;
        // …and the moved buffer's tab belongs to the neighbor's pane
        self.buffers.items[moved].last_win = target;
        const mlen = self.buffers.items[moved].pt.len();
        self.windows.items[target].cursor = @min(self.windows.items[target].cursor, mlen);
        if (self.buffers.items.len <= 1) {
            // the last buffer left this window — nothing else to show:
            // close the window (focus moves to a surviving leaf)
            self.closeWindow();
            return;
        }
        // the current window shows the next buffer instead — switchTo does
        // the assignment plus the per-buffer state cleanup (LSP retarget,
        // inlay/diagnostic/hover invalidation, git status refresh)
        self.switchTo((moved + 1) % self.buffers.items.len);
    }
    pub fn create(init: std.process.Init) !*App {
        const self = try init.gpa.create(App);
        errdefer init.gpa.destroy(self);

        const tty_buffer = try init.gpa.alloc(u8, 4096);
        errdefer init.gpa.free(tty_buffer);
        var tty = vaxis.Tty.init(init.io, tty_buffer) catch |e| {
            init.gpa.free(tty_buffer);
            std.process.fatal("oz: tty init failed: {s}", .{@errorName(e)});
        };
        const opts: vaxis.Vaxis.Options = .{
            .kitty_keyboard_flags = .{
                .disambiguate = true,
                .report_events = true,
                .report_alternate_keys = true,
                .report_all_as_ctl_seqs = true,
                .report_text = true,
            },
            .system_clipboard_allocator = init.gpa,
        };
        var vx = try vaxis.init(init.io, init.gpa, init.environ_map, opts);
        errdefer vx.deinit(init.gpa, tty.writer());

        self.* = .{
            .io = init.io,
            .alloc = init.gpa,
            .env_map = init.environ_map,
            .theme = theme.withItalics(theme.default, !std.mem.eql(u8, init.environ_map.get("OZ_NO_ITALIC") orelse "", "1")),
            .italics_enabled = !std.mem.eql(u8, init.environ_map.get("OZ_NO_ITALIC") orelse "", "1"),
            .scope_underline = !std.mem.eql(u8, init.environ_map.get("OZ_NO_SCOPE_UNDERLINE") orelse "", "1"),
            .demo_focus_frame = std.mem.eql(u8, init.environ_map.get("OZ_DEMO_FOCUS_FRAME") orelse "", "1"),
            .vx = vx,
            .tty = tty,
            .tty_buffer = tty_buffer,
            .loop = undefined,
            .markdown_images = .init(init.gpa),
            .state = editor.Mode.State.init(),
            .buffers = .empty,
            .cmdline = .empty,
            .cmd_history = .empty,
            .mc = editor.MultiCursor.init(init.gpa),
            .picker_files = .empty,
            .picker_input = .empty,
            .picker_matches = .empty,
        };
        try self.buffers.append(init.gpa, .{
            .pt = try buffer.PieceTable.init(init.gpa, ""),
            .history = buffer.History.init(init.gpa),
        });
        // one window showing buffer 0 (the initial empty buffer)
        try self.windows.append(init.gpa, .{ .buf = 0, .id = self.newWindowId() });
        const leaf = try init.gpa.create(WinNode);
        leaf.* = .{ .leaf = 0 };
        self.win_root = leaf;
        errdefer init.gpa.destroy(leaf);
        // Register the startup workspace slot "main": a moved-from shell
        // (name only) — the live initial state above stays in the App
        // fields, which ARE the current workspace (swap-on-switch model).
        {
            const main_name = try init.gpa.dupe(u8, "main");
            errdefer init.gpa.free(main_name);
            try self.workspaces.append(init.gpa, .{
                .name = main_name,
                .buffers = .empty,
                .windows = .empty,
                .win_root = null,
                .current = 0,
                .current_win = 0,
            });
        }
        // NOTE: loop holds pointers to self.tty / self.vx, so the App must
        // stay at a stable address (heap) — never move it after this.
        self.loop = vaxis.Loop(vaxis.Event).init(init.io, &self.tty, &self.vx);
        try self.loop.installResizeHandler();
        // Probe the native clipboard tool once (pbcopy / wl-copy / xclip /
        // xsel); the cached result gates the native half of every register
        // push and the p/P clipboard read.
        self.detectClipboardTool();
        return self;
    }

    pub fn destroy(self: *App) void {
        self.deinit();
        self.alloc.destroy(self);
    }

    pub fn deinit(self: *App) void {
        @import("app/mermaid.zig").State.deinit(self);
        if (self.home_search) |job| job.destroy();
        if (self.cell_edit) |*cell| cell.deinit(self.alloc);
        if (self.pending_filetree_create) |path| self.alloc.free(path);
        self.navigator_git.deinit(self);
        self.loop.stop();
        self.review.deinit(self.alloc);
        // An in-flight LSP attach must be cancelled and joined before the
        // pieces it borrows (env_map, io, the vaxis loop its wake posts to)
        // go away.
        self.cancelLspStart();
        // Stop and join the AI stream worker before the io/env it borrowed
        // and the vaxis loop it renders into go away.
        self.deinitAi();
        self.deinitInline();
        self.deinitAgentEdit();
        var image_it = self.markdown_images.iterator();
        while (image_it.next()) |entry| {
            switch (entry.value_ptr.*) {
                .loaded => |image| self.vx.freeImage(self.tty.writer(), image.id),
                .failed => {},
            }
            self.alloc.free(entry.key_ptr.*);
        }
        self.markdown_images.deinit();
        self.markdown_placed_images.deinit(self.alloc);
        self.markdown_visible_images.deinit(self.alloc);
        self.vx.deinit(self.alloc, self.tty.writer());
        self.tty.deinit();
        self.alloc.free(self.tty_buffer);
        // current workspace state (the App fields)
        for (self.buffers.items) |*buf| self.deinitBuffer(buf);
        self.buffers.deinit(self.alloc);
        if (self.win_root) |root| self.freeWinTree(root);
        self.windows.deinit(self.alloc);
        // every non-current workspace slot holds a complete state of its
        // own (buffers/windows/win_root plus its own file tree); the
        // current slot is a moved-from shell whose buffers/windows are
        // already empty. All slots own their `name`.
        for (self.workspaces.items, 0..) |*ws, i| {
            if (i != self.current_ws) {
                for (ws.buffers.items) |*buf| self.deinitBuffer(buf);
                ws.buffers.deinit(self.alloc);
                if (ws.win_root) |root| self.freeWinTree(root);
                ws.windows.deinit(self.alloc);
                if (ws.filetree_root) |root| self.freeFiletreeNode(root);
                ws.filetree_rows.deinit(self.alloc);
                if (ws.project_root) |p| self.alloc.free(p);
            }
            self.alloc.free(ws.name);
        }
        self.workspaces.deinit(self.alloc);
        self.cmdline.deinit(self.alloc);
        for (self.cmd_history.items) |h| self.alloc.free(h);
        self.cmd_history.deinit(self.alloc);
        for (self.cmd_complete_names.items) |n| self.alloc.free(n);
        self.cmd_complete_names.deinit(self.alloc);
        if (self.msg) |m| self.alloc.free(m);
        if (self.last_search) |q| self.alloc.free(q);
        self.paste_buf.deinit(self.alloc);
        if (self.yank_buffer) |b| self.alloc.free(b);
        for (self.macros) |m| {
            if (m) |keys| self.alloc.free(keys);
        }
        self.macro_rec_buf.deinit(self.alloc);
        if (self.em_matches.len > 0) self.alloc.free(self.em_matches);
        self.mc.deinit();
        if (self.filetree_root) |root| self.freeFiletreeNode(root);
        self.filetree_rows.deinit(self.alloc);
        if (self.project_root) |p| self.alloc.free(p);
        self.notes.deinit(self.alloc);
        for (self.recent_files.items) |f| self.alloc.free(f);
        self.recent_files.deinit(self.alloc);
        for (self.picker_files.items) |f| self.alloc.free(f);
        self.picker_files.deinit(self.alloc);
        if (self.picker_root) |p| self.alloc.free(p);
        for (self.grep_results.items) |g| {
            self.alloc.free(g.path);
            self.alloc.free(g.text);
        }
        self.grep_results.deinit(self.alloc);
        if (self.preview_hl) |*h| h.deinit();
        if (self.preview_text) |t| self.alloc.free(t);
        if (self.preview_path) |p| self.alloc.free(p);
        self.picker_input.deinit(self.alloc);
        self.picker_matches.deinit(self.alloc);
        if (self.lsp_client) |c| c.deinit();
        for (self.lsp_diagnostics.items) |*d| self.alloc.free(d.message);
        self.lsp_diagnostics.deinit(self.alloc);
        if (self.nav_slot) |*v| json_rpc.freeValue(self.alloc, v);
        if (self.passive_slot) |*v| json_rpc.freeValue(self.alloc, v);
        if (self.nav_hover_text) |t| self.alloc.free(t);
        for (self.nav_locations.items) |*l| self.alloc.free(l.uri);
        self.nav_locations.deinit(self.alloc);
        if (self.completion_slot) |*v| json_rpc.freeValue(self.alloc, v);
        if (self.completion_resolve_slot) |*v| json_rpc.freeValue(self.alloc, v);
        if (self.format_slot) |*v| json_rpc.freeValue(self.alloc, v);
        if (self.format_request) |*r| r.deinit(self.alloc);
        if (self.inlay_slot) |*v| json_rpc.freeValue(self.alloc, v);
        if (self.outline_slot) |*v| json_rpc.freeValue(self.alloc, v);
        for (self.inlay_hints.items) |*h| self.alloc.free(h.label);
        self.inlay_hints.deinit(self.alloc);
        for (self.completion_words.items) |*it| it.deinit(self.alloc);
        self.completion_words.deinit(self.alloc);
        self.completion_path_cache.deinit(self.alloc);
        // M3a git state
        if (self.git_job) |job| {
            if (job.thread) |t| t.join(); // let the worker finish, then free
            self.alloc.free(job.path);
            self.alloc.free(job.cwd);
            job.diff.deinit(self.alloc);
            if (job.out) |o| self.alloc.free(o);
            if (job.branch) |b| self.alloc.free(b);
            if (job.msg) |m| self.alloc.free(m);
            self.alloc.destroy(job);
        }
        if (self.git_branch) |b| self.alloc.free(b);
        if (self.git_diff_path) |p| self.alloc.free(p);
        if (self.git_queued) |q| self.alloc.free(q.path);
        self.git_diff.deinit(self.alloc);
        self.clearBlameGhostLabel();
        if (self.git_blame) |*b| b.deinit(self.alloc);
        if (self.git_blame_path) |bp| self.alloc.free(bp);
        if (self.git_preview) |p| self.alloc.free(p.text);
        // M3b embedded terminal (kills the child, joins the reader thread)
        if (term.supported) {
            if (self.term_pane) |*tp| {
                tp.t.destroy();
                if (tp.title) |x| self.alloc.free(x);
            }
        }
    }

    // ------------------------------------------------------------------
    // Domain aliases: method/type bodies live in src/app/<domain>.zig
    // (physical split of the original src/main.zig; decl aliases keep the
    // original call sites working unchanged).
    // ------------------------------------------------------------------
    // ---- dashboard → src/app/dashboard.zig ----
    pub const isDashboard = @import("app/dashboard.zig").isDashboard;
    pub const dashboardKey = @import("app/dashboard.zig").dashboardKey;
    pub const addRecent = @import("app/dashboard.zig").addRecent;
    // ---- easymotion → src/app/easymotion.zig ----
    pub const handleEasyMotionKey = @import("app/easymotion.zig").handleEasyMotionKey;
    pub const endEasyMotion = @import("app/easymotion.zig").endEasyMotion;
    pub const deleteBeforeCursor = @import("app/easymotion.zig").deleteBeforeCursor;
    pub const deleteWordBefore = @import("app/easymotion.zig").deleteWordBefore;
    // ---- number → src/app/number.zig ----
    pub const isDigitByte = @import("app/number.zig").isDigitByte;
    pub const numberAtDigit = @import("app/number.zig").numberAtDigit;
    pub const numberAtOrAfter = @import("app/number.zig").numberAtOrAfter;
    pub const firstNumberInLine = @import("app/number.zig").firstNumberInLine;
    pub const replaceNumber = @import("app/number.zig").replaceNumber;
    pub const execNumberDeltaAtCursor = @import("app/number.zig").execNumberDeltaAtCursor;
    pub const execSelectionNumberDelta = @import("app/number.zig").execSelectionNumberDelta;
    pub const execSelectionNumberColumn = @import("app/number.zig").execSelectionNumberColumn;
    pub const pasteBuffer = @import("app/number.zig").pasteBuffer;
    pub const putRegister = @import("app/number.zig").putRegister;
    pub const Number = @import("app/number.zig").Number;
    // ---- clipboard → src/app/clipboard.zig ----
    pub const detectClipboardTool = @import("app/clipboard.zig").detectClipboardTool;
    pub const pushSystemClipboard = @import("app/clipboard.zig").pushSystemClipboard;
    pub const readSystemClipboard = @import("app/clipboard.zig").readSystemClipboard;
    // ---- diagnostics → src/app/diagnostics.zig ----
    pub const gotoDiagnostic = @import("app/diagnostics.zig").gotoDiagnostic;
    pub const showLineDiagnostics = @import("app/diagnostics.zig").showLineDiagnostics;
    pub const toggleDiagnosticsList = @import("app/diagnostics.zig").toggleDiagnosticsList;
    pub const diagnosticsListKey = @import("app/diagnostics.zig").diagnosticsListKey;
    // ---- navigation → src/app/navigation.zig ----
    pub const requestNav = @import("app/navigation.zig").requestNav;
    pub const processNav = @import("app/navigation.zig").processNav;
    pub const processPassiveNav = @import("app/navigation.zig").processPassiveNav;
    pub const passiveContext = @import("app/navigation.zig").passiveContext;
    pub const invalidatePassiveHints = @import("app/navigation.zig").invalidatePassiveHints;
    // ---- completion request context (insert-mode list lifecycle) ----
    pub const completionContext = @import("app/completion.zig").completionContext;
    pub const syncCompletionContext = @import("app/completion.zig").syncCompletionContext;
    pub const invalidateCompletionContext = @import("app/completion.zig").invalidateCompletionContext;
    pub const navHoverAlive = @import("app/navigation.zig").navHoverAlive;
    pub const scrollHover = @import("app/navigation.zig").scrollHover;
    pub const syncPassiveFocus = @import("app/navigation.zig").syncPassiveFocus;
    pub const clearNavOverlays = @import("app/navigation.zig").clearNavOverlays;
    pub const clearHover = @import("app/navigation.zig").clearHover;
    pub const jumpToLocation = @import("app/navigation.zig").jumpToLocation;
    pub const navListKey = @import("app/navigation.zig").navListKey;
    // ---- keyboard hints (M2.6a) → src/app/hint_ui.zig ----
    pub const HintAction = app_hints.Action;
    pub const HintRect = app_hints.Rect;
    pub const beginHintMode = @import("app/hint_ui.zig").beginHintMode;
    pub const addHintTarget = @import("app/hint_ui.zig").addHintTarget;
    pub const drawHintOverlay = @import("app/hint_ui.zig").drawHintOverlay;
    pub const handleHintKey = @import("app/hint_ui.zig").handleHintKey;
    pub const execHintAction = @import("app/hint_ui.zig").execHintAction;
    // ---- mouse (feat/mouse) → src/app/mouse_ui.zig ----
    pub const MouseState = app_mouse.State;
    pub const MouseClickAction = app_mouse.ClickAction;
    pub const MouseScroll = app_mouse.Scroll;
    pub const enableMouse = @import("app/mouse_ui.zig").enableMouse;
    pub const disableMouse = @import("app/mouse_ui.zig").disableMouse;
    pub const beginMouseFrame = @import("app/mouse_ui.zig").beginMouseFrame;
    pub const mouseTargetsCollecting = @import("app/mouse_ui.zig").mouseTargetsCollecting;
    pub const addMouseHintTarget = @import("app/mouse_ui.zig").addMouseHintTarget;
    pub const addMousePaneTarget = @import("app/mouse_ui.zig").addMousePaneTarget;
    pub const addMouseSeparatorTarget = @import("app/mouse_ui.zig").addMouseSeparatorTarget;
    pub const addMouseScrollTarget = @import("app/mouse_ui.zig").addMouseScrollTarget;
    pub const handleMouse = @import("app/mouse_ui.zig").handleMouse;
    // ---- terminal → src/app/terminal.zig ----
    pub const termCwd = @import("app/terminal.zig").termCwd;
    pub const termRect = @import("app/terminal.zig").termRect;
    pub const drawTerm = @import("app/terminal.zig").drawTerm;
    pub const toggleTerm = @import("app/terminal.zig").toggleTerm;
    pub const closeTerm = @import("app/terminal.zig").closeTerm;
    pub const handleTerminalKey = @import("app/terminal.zig").handleTerminalKey;
    pub const launchLazygit = @import("app/terminal.zig").launchLazygit;
    // ---- git → src/app/git.zig ----
    pub const spawnGitJob = @import("app/git.zig").spawnGitJob;
    pub const consumeGitJob = @import("app/git.zig").consumeGitJob;
    pub const finishGitJob = @import("app/git.zig").finishGitJob;
    pub const scheduleGitStatus = @import("app/git.zig").scheduleGitStatus;
    pub const gitMarksStaleNow = @import("app/git.zig").gitMarksStaleNow;
    pub const gitRefreshSoon = @import("app/git.zig").gitRefreshSoon;
    pub const gitShiftForEdit = @import("app/git.zig").gitShiftForEdit;
    pub const gitShiftInsertAt = @import("app/git.zig").gitShiftInsertAt;
    pub const gotoHunk = @import("app/git.zig").gotoHunk;
    pub const applyHunk = @import("app/git.zig").applyHunk;
    pub const previewHunk = @import("app/git.zig").previewHunk;
    pub const showHunkPreview = @import("app/git.zig").showHunkPreview;
    pub const gitPreviewKey = @import("app/git.zig").gitPreviewKey;
    pub const closeGitPreview = @import("app/git.zig").closeGitPreview;
    pub const toggleBlame = @import("app/git.zig").toggleBlame;
    pub const clearBlameGhostLabel = @import("app/git.zig").clearBlameGhostLabel;
    pub const clearSpanCache = @import("app/git.zig").clearSpanCache;
    pub const maybeLoadBlame = @import("app/git.zig").maybeLoadBlame;
    // ---- buffers → src/app/buffers.zig ----
    pub const switchTo = @import("app/buffers.zig").switchTo;
    pub const switchBuffer = @import("app/buffers.zig").switchBuffer;
    pub const targetWindowForOpen = @import("app/buffers.zig").targetWindowForOpen;
    pub const loadPieceTable = @import("app/buffers.zig").loadPieceTable;
    pub const openInBuffer = @import("app/buffers.zig").openInBuffer;
    pub const openInCurrentWindow = @import("app/buffers.zig").openInCurrentWindow;
    pub const splitFileWindow = @import("app/buffers.zig").splitFileWindow;
    pub const teardownLsp = @import("app/buffers.zig").teardownLsp;
    pub const closeBufferAt = @import("app/buffers.zig").closeBufferAt;
    pub const closeCurrentBuffer = @import("app/buffers.zig").closeCurrentBuffer;
    pub const beginInsertSession = @import("app/buffers.zig").beginInsertSession;
    pub const endInsertSession = @import("app/buffers.zig").endInsertSession;
    // ---- workspace → src/app/workspace.zig ----
    pub const deinitBuffer = @import("app/workspace.zig").deinitBuffer;
    pub const wsSwitchTo = @import("app/workspace.zig").wsSwitchTo;
    pub const wsNew = @import("app/workspace.zig").wsNew;
    pub const wsSwitchDelta = @import("app/workspace.zig").wsSwitchDelta;
    pub const wsRenameStart = @import("app/workspace.zig").wsRenameStart;
    pub const execWsRename = @import("app/workspace.zig").execWsRename;
    pub const wsDelete = @import("app/workspace.zig").wsDelete;
    pub const wsKillSession = @import("app/workspace.zig").wsKillSession;
    pub const curWsName = @import("app/workspace.zig").curWsName;
    // ---- cmdline → src/app/cmdline.zig ----
    pub const handleCommandKey = @import("app/cmdline.zig").handleCommandKey;
    pub const pasteCommandText = @import("app/cmdline.zig").pasteCommandText;
    pub const completeCommandName = @import("app/cmdline.zig").completeCommandName;
    pub const completeCommandPath = @import("app/cmdline.zig").completeCommandPath;
    pub const clearCmdCompleteNames = @import("app/cmdline.zig").clearCmdCompleteNames;
    pub const pushHistory = @import("app/cmdline.zig").pushHistory;
    pub const loadHistory = @import("app/cmdline.zig").loadHistory;
    pub const execCommand = @import("app/cmdline.zig").execCommand;
    pub const execTheme = @import("app/cmdline.zig").execTheme;
    pub const loadTheme = @import("app/cmdline.zig").loadTheme;
    pub const saveTheme = @import("app/cmdline.zig").saveTheme;
    pub const execSubstitute = @import("app/cmdline.zig").execSubstitute;
    pub const listBuffers = @import("app/cmdline.zig").listBuffers;
    pub const setMsg = @import("app/cmdline.zig").setMsg;
    // ---- search → src/app/search.zig ----
    pub const execSearch = @import("app/search.zig").execSearch;
    pub const repeatSearch = @import("app/search.zig").repeatSearch;
    pub const searchOnce = @import("app/search.zig").searchOnce;
    pub const beginSearch = @import("app/search.zig").beginSearch;
    pub const restoreSearchOrigin = @import("app/search.zig").restoreSearchOrigin;
    pub const previewSearch = @import("app/search.zig").previewSearch;
    pub const activeSearchQuery = @import("app/search.zig").activeSearchQuery;
    pub const searchCountText = @import("app/search.zig").searchCountText;
    pub const leadingIndent = @import("app/search.zig").leadingIndent;
    pub const invalidateInlayHints = @import("app/search.zig").invalidateInlayHints;
    pub const adjustInlayHintsInsert = @import("app/search.zig").adjustInlayHintsInsert;
    pub const adjustInlayHintsDelete = @import("app/search.zig").adjustInlayHintsDelete;
    pub const adjustInlayHintsLineOpen = @import("app/search.zig").adjustInlayHintsLineOpen;
    pub const lineHints = @import("app/search.zig").lineHints;
    pub const absolutePath = @import("app/search.zig").absolutePath;
    pub const writeBuffer = @import("app/search.zig").writeBuffer;
    pub const writeBufferForce = @import("app/search.zig").writeBufferForce;
    pub const saveFile = @import("app/search.zig").saveFile;
    pub const openFile = @import("app/search.zig").openFile;
    pub const insertText = @import("app/search.zig").insertText;
    pub const pasteText = @import("app/search.zig").pasteText;
    pub const pasteAccumulate = @import("app/search.zig").pasteAccumulate;
    // ---- completion → src/app/completion.zig ----
    pub const isWordByte = @import("app/completion.zig").isWordByte;
    pub const containsIgnoreCase = @import("app/completion.zig").containsIgnoreCase;
    pub const kindGlyph = @import("app/completion.zig").kindGlyph;
    pub const startCompletion = @import("app/completion.zig").startCompletion;
    pub const requestLspCompletion = @import("app/completion.zig").requestLspCompletion;
    pub const isCompletionTriggerText = @import("app/completion.zig").isCompletionTriggerText;
    pub const maybeAutoComplete = @import("app/completion.zig").maybeAutoComplete;
    pub const processCompletion = @import("app/completion.zig").processCompletion;
    pub const processCompletionResolve = @import("app/completion.zig").processCompletionResolve;
    pub const maybeResolveCompletion = @import("app/completion.zig").maybeResolveCompletion;
    pub const moveCompletion = @import("app/completion.zig").moveCompletion;
    pub const scrollCompletionDocs = @import("app/completion.zig").scrollCompletionDocs;
    pub const completionDocsVisible = @import("app/completion.zig").completionDocsVisible;
    pub const completionResolveWaiting = @import("app/completion.zig").completionResolveWaiting;
    // ---- block_insert → src/app/block_insert.zig ----
    pub const charBoundaryForward = @import("app/block_insert.zig").charBoundaryForward;
    pub const charLenAt = @import("app/block_insert.zig").charLenAt;
    pub const blockRect = @import("app/block_insert.zig").blockRect;
    pub const applyBlockOp = @import("app/block_insert.zig").applyBlockOp;
    pub const blockInsert = @import("app/block_insert.zig").blockInsert;
    pub const placeBlockCursors = @import("app/block_insert.zig").placeBlockCursors;
    pub const handleMcInsertKey = @import("app/block_insert.zig").handleMcInsertKey;
    pub const mcInsertText = @import("app/block_insert.zig").mcInsertText;
    pub const mcBackspace = @import("app/block_insert.zig").mcBackspace;
    pub const mcDeleteWordBefore = @import("app/block_insert.zig").mcDeleteWordBefore;
    pub const exitMcInsert = @import("app/block_insert.zig").exitMcInsert;
    pub const mcSyncCursor = @import("app/block_insert.zig").mcSyncCursor;
    pub const BlockRect = @import("app/block_insert.zig").BlockRect;
    // ---- editing → src/app/editing.zig ----
    pub const pairCloser = @import("app/editing.zig").pairCloser;
    pub const autoPairInsert = @import("app/editing.zig").autoPairInsert;
    pub const autoPairBackspace = @import("app/editing.zig").autoPairBackspace;
    pub const setRegister = @import("app/editing.zig").setRegister;
    pub const applyOpRange = @import("app/editing.zig").applyOpRange;
    pub const applyOpRangeEx = @import("app/editing.zig").applyOpRangeEx;
    pub const execSurround = @import("app/editing.zig").execSurround;
    pub const surroundRange = @import("app/editing.zig").surroundRange;
    pub const execAlign = @import("app/editing.zig").execAlign;
    pub const applyEdit = @import("app/editing.zig").applyEdit;
    pub const isVisual = @import("app/editing.zig").isVisual;
    pub const toggleCommentLine = @import("app/editing.zig").toggleCommentLine;
    pub const exitVisual = @import("app/editing.zig").exitVisual;
    pub const exitVisualAfterOp = @import("app/editing.zig").exitVisualAfterOp;
    pub const mcSelectNext = @import("app/editing.zig").mcSelectNext;
    pub const mcChangeWords = @import("app/editing.zig").mcChangeWords;
    pub const SelEnd = @import("app/editing.zig").SelEnd;
    // ---- filetree → src/app/filetree.zig ----
    pub const toggleFiletree = @import("app/filetree.zig").toggleFiletree;
    pub const walkTreeLevel = @import("app/filetree.zig").walkTreeLevel;
    pub const sortTreeChildren = @import("app/filetree.zig").sortTreeChildren;
    pub const expandDir = @import("app/filetree.zig").expandDir;
    pub const collapseDir = @import("app/filetree.zig").collapseDir;
    pub const rebuildFiletreeRows = @import("app/filetree.zig").rebuildFiletreeRows;
    pub const appendTreeRows = @import("app/filetree.zig").appendTreeRows;
    pub const filetreeNodeAt = @import("app/filetree.zig").filetreeNodeAt;
    pub const rowIndexOf = @import("app/filetree.zig").rowIndexOf;
    pub const locateInFiletree = @import("app/filetree.zig").locateInFiletree;
    pub const revealPath = @import("app/filetree.zig").revealPath;
    pub const filetreeKey = @import("app/filetree.zig").filetreeKey;
    pub const moveFiletreeCursor = @import("app/filetree.zig").moveFiletreeCursor;
    pub const activateFiletreeSelection = @import("app/filetree.zig").activateFiletreeSelection;
    pub const freeFiletreeNode = @import("app/filetree.zig").freeFiletreeNode;
    pub const detectProjectRoot = @import("app/filetree.zig").detectProjectRoot;
    pub const currentRootDir = @import("app/filetree.zig").currentRootDir;
    pub const cwdPath = @import("app/filetree.zig").cwdPath;
    pub const setProjectRoot = @import("app/filetree.zig").setProjectRoot;
    pub const TreeNode = @import("app/filetree.zig").TreeNode;
    pub const FiletreeRow = @import("app/filetree.zig").FiletreeRow;
    // ---- notes + navigator (M2b1) → src/app/notes.zig ----
    pub const notesDir = @import("app/notes.zig").notesDir;
    pub const notesIsPath = @import("app/notes.zig").notesIsPath;
    pub const refreshNotes = @import("app/notes.zig").refreshNotes;
    pub const notesDidSave = @import("app/notes.zig").notesDidSave;
    pub const openNoteAt = @import("app/notes.zig").openNoteAt;
    pub const createNote = @import("app/notes.zig").createNote;
    pub const navigatorSetTab = @import("app/notes.zig").navigatorSetTab;
    pub const navigatorScrollBy = @import("app/notes.zig").navigatorScrollBy;
    pub const navigatorCycleTab = @import("app/notes.zig").navigatorCycleTab;
    pub const navigatorKey = @import("app/notes.zig").navigatorKey;
    pub const navigatorCompact = @import("app/notes.zig").navigatorCompact;
    pub const navigatorEnter = @import("app/notes.zig").navigatorEnter;
    pub const navigatorPeekClose = @import("app/notes.zig").navigatorPeekClose;
    pub const closeNavigator = @import("app/notes.zig").closeNavigator;
    pub const navigatorAttachSelectedThread = @import("app/notes.zig").navigatorAttachSelectedThread;
    pub const navigatorNewThread = @import("app/notes.zig").navigatorNewThread;
    pub const navigatorCursorRow = @import("app/notes.zig").navigatorCursorRow;
    // ---- lsp_edit → src/app/lsp_edit.zig ----
    pub const requestRename = @import("app/lsp_edit.zig").requestRename;
    pub const execRename = @import("app/lsp_edit.zig").execRename;
    pub const freeSimpleDocParams = @import("app/lsp_edit.zig").freeSimpleDocParams;
    pub const requestFormat = @import("app/lsp_edit.zig").requestFormat;
    pub const processFormat = @import("app/lsp_edit.zig").processFormat;
    pub const requestInlayHints = @import("app/lsp_edit.zig").requestInlayHints;
    pub const processInlay = @import("app/lsp_edit.zig").processInlay;
    pub const requestOutline = @import("app/lsp_edit.zig").requestOutline;
    pub const processOutline = @import("app/lsp_edit.zig").processOutline;
    pub const collectCompletionWords = @import("app/lsp_edit.zig").collectCompletionWords;
    pub const countCompletionWord = @import("app/lsp_edit.zig").countCompletionWord;
    pub const acceptCompletion = @import("app/lsp_edit.zig").acceptCompletion;
    pub const closeCompletion = @import("app/lsp_edit.zig").closeCompletion;
    pub const insertNewline = @import("app/lsp_edit.zig").insertNewline;
    pub const deleteToEol = @import("app/lsp_edit.zig").deleteToEol;
    // ---- lsp → src/app/lsp.zig ----
    pub const ensureLsp = @import("app/lsp.zig").ensureLsp;
    pub const lspStartMain = @import("app/lsp.zig").lspStartMain;
    pub const cancelLspStart = @import("app/lsp.zig").cancelLspStart;
    pub const finishLspStart = @import("app/lsp.zig").finishLspStart;
    pub const lspWake = @import("app/lsp.zig").lspWake;
    pub const curText = @import("app/lsp.zig").curText;
    pub const lspPositionAt = @import("app/lsp.zig").lspPositionAt;
    pub const utf16Units = @import("app/lsp.zig").utf16Units;
    pub const clearDiagnostics = @import("app/lsp.zig").clearDiagnostics;
    pub const lspHandler = @import("app/lsp.zig").lspHandler;
    pub const markDirtyBase = @import("app/lsp.zig").markDirtyBase;
    pub const markDirty = @import("app/lsp.zig").markDirty;
    // fold-aware edit/history wrappers (app/fold_edit.zig)
    pub const recordEdit = @import("app/fold_edit.zig").recordEdit;
    pub const recordEditBuffer = @import("app/fold_edit.zig").recordEditBuffer;
    pub const historyApply = @import("app/fold_edit.zig").historyApply;
    pub const reanchorAfterDirectReplace = @import("app/fold_edit.zig").reanchorAfterDirectReplace;
    pub const markDirtyHistory = @import("app/lsp.zig").markDirtyHistory;
    pub const markDirtyRange = @import("app/lsp.zig").markDirtyRange;
    pub const syncLspFull = @import("app/lsp.zig").syncLspFull;
    // ---- picker → src/app/picker.zig ----
    pub const openPicker = @import("app/picker.zig").openPicker;
    pub const openBufferPicker = @import("app/picker.zig").openBufferPicker;
    pub const openRecentPicker = @import("app/picker.zig").openRecentPicker;
    pub const openKeymapPicker = @import("app/picker.zig").openKeymapPicker;
    pub const openThemePicker = @import("app/picker.zig").openThemePicker;
    pub const bufferName = @import("app/picker.zig").bufferName;
    pub const openGrepPicker = @import("app/picker.zig").openGrepPicker;
    pub const runGrep = @import("app/picker.zig").runGrep;
    pub const freeGrepPreview = @import("app/picker.zig").freeGrepPreview;
    pub const refreshGrepPreview = @import("app/picker.zig").refreshGrepPreview;
    pub const refreshNavPreview = @import("app/picker.zig").refreshNavPreview;
    pub const loadPreview = @import("app/picker.zig").loadPreview;
    pub const renderGrepPreviewRow = @import("app/picker.zig").renderGrepPreviewRow;
    pub const handlePickerKey = @import("app/picker.zig").handlePickerKey;
    pub const applyThemePreview = @import("app/picker.zig").applyThemePreview;
    pub const pickerRefilter = @import("app/picker.zig").pickerRefilter;
    pub const closePicker = @import("app/picker.zig").closePicker;
    pub const wsOpenPicker = @import("app/picker.zig").wsOpenPicker;
    pub const GrepResult = @import("app/picker.zig").GrepResult;
    // ---- input → src/app/input.zig ----
    pub const handleKey = @import("app/input.zig").handleKey;
    pub const exitInsert = @import("app/input.zig").exitInsert;
    // ---- macro → src/app/macro.zig ----
    pub const execMacro = @import("app/macro.zig").execMacro;
    pub const macroStopRecord = @import("app/macro.zig").macroStopRecord;
    // ---- highlight → src/app/highlight.zig ----
    pub const newHighlighter = @import("app/highlight.zig").newHighlighter;
    pub const visibleSpansFor = @import("app/highlight.zig").visibleSpansFor;
    pub const visibleDecorsFor = @import("app/highlight.zig").visibleDecorsFor;
    pub const visibleMarkdownFor = @import("app/highlight.zig").visibleMarkdownFor;
    pub const loadRecent = @import("app/highlight.zig").loadRecent;
    pub const saveRecent = @import("app/highlight.zig").saveRecent;
    pub const execOpMotion = @import("app/highlight.zig").execOpMotion;
    pub const execAction = @import("app/highlight.zig").execAction;
    pub const performHistoryStep = @import("app/highlight.zig").performHistoryStep;
    pub const HistoryOutcome = @import("app/highlight.zig").HistoryOutcome;
    pub const replaceCharsAtCursor = @import("app/highlight.zig").replaceCharsAtCursor;
    // ---- AI workspace → src/app/ai.zig ----
    pub const toggleAiPanel = app_ai.toggleAiPanel;
    pub const toggleAiFocus = app_ai.toggleAiFocus;
    pub const clearAgentFocus = app_ai.clearAgentFocus;
    pub const focusAiRail = app_ai.focusAiRail;
    pub const prepareAiRail = app_ai.prepareAiRail;
    pub const aiNewThread = app_ai.aiNewThread;
    pub const aiSelectThread = app_ai.aiSelectThread;
    pub const aiFocusPrompt = app_ai.aiFocusPrompt;
    pub const aiSetWorkboxTab = app_ai.aiSetWorkboxTab;
    pub const aiToggleToolCard = app_ai.aiToggleToolCard;
    pub const aiScrollWheel = app_ai.aiScrollWheel;
    pub const aiMoveThreadCursor = app_ai.aiMoveThreadCursor;
    pub const ensureAi = app_ai.ensureAi;
    pub const aiLoadConfig = app_ai.aiLoadConfig;
    pub const aiSetError = app_ai.aiSetError;
    pub const aiSetErrorFmt = app_ai.aiSetErrorFmt;
    pub const aiStreaming = app_ai.aiStreaming;
    pub const deinitAi = app_ai.deinitAi;
    pub const handleAiKey = app_ai.handleAiKey;
    pub const aiPaste = app_ai.aiPaste;
    pub const aiScroll = app_ai.aiScroll;
    pub const aiCancel = app_ai.aiCancel;
    pub const aiSend = app_ai.aiSend;
    pub const drainAi = app_ai.drainAi;
    pub const drainToolJobs = app_ai.drainToolJobs;
    pub const aiLayout = app_ai.aiLayout;
    pub const resizeAiRail = app_ai.resizeAiRail;
    pub const setAiRailWidth = app_ai.setAiRailWidth;
    pub const aiEditorWidth = app_ai.aiEditorWidth;
    pub const aiStatusText = app_ai.aiStatusText;
    pub const aiStatusTextCompact = app_ai.aiStatusTextCompact;
    pub const aiStatusTextMini = app_ai.aiStatusTextMini;
    pub const drawAiRail = app_ai.drawAiRail;
    pub const AiSession = app_ai.Session;
    pub const AiMessage = app_ai.Message;
    pub const AiStatus = app_ai.Status;
    pub const AiThread = app_ai.AgentThread;
    pub const AiFocus = app_ai.Focus;
    pub const AiWorkboxTab = app_ai.WorkboxTab;
    // ---- inline assistant (M2b2) → src/app/inline_ui.zig ----
    pub const inlinePromptOpen = app_inline.inlinePromptOpen;
    pub const inlinePendingCount = app_inline.inlinePendingCount;
    pub const inlineStreaming = app_inline.inlineStreaming;
    pub const deinitInline = app_inline.deinitInline;
    pub const startInlineEdit = app_inline.startInlineEdit;
    pub const handleInlineKey = app_inline.handleInlineKey;
    pub const inlinePaste = app_inline.inlinePaste;
    pub const submitInlineEdit = app_inline.submitInlineEdit;
    pub const inlineCancel = app_inline.inlineCancel;
    pub const drainInline = app_inline.drainInline;
    pub const inlineApprove = app_inline.inlineApprove;
    pub const inlineReject = app_inline.inlineReject;
    pub const inlineScrollBy = app_inline.inlineScrollBy;
    pub const handleInlineChangesKey = app_inline.handleInlineChangesKey;
    pub const drawInlinePrompt = app_inline.drawInlinePrompt;
    pub const drawInlineChanges = app_inline.drawInlineChanges;
    pub const InlineSession = app_inline.Session;
    // ---- staged agent edits (M3b1) → src/app/agent_edit_ui.zig ----
    pub const deinitAgentEdit = app_agent_edit.deinitAgentEdit;
    pub const agentEditAnyPending = app_agent_edit.agentEditAnyPending;
    pub const agentEditVisible = app_agent_edit.agentEditVisible;
    pub const agentEditPendingCount = app_agent_edit.agentEditPendingCount;
    pub const reviewPendingCount = app_agent_edit.reviewPendingCount;
    pub const agentEditApprove = app_agent_edit.agentEditApprove;
    pub const agentEditReject = app_agent_edit.agentEditReject;
    pub const agentPatchUndo = app_agent_edit.agentPatchUndo;
    pub const agentPatchRedo = app_agent_edit.agentPatchRedo;
    pub const agentEditSelectFile = app_agent_edit.agentEditSelectFile;
    pub const agentEditScrollBy = app_agent_edit.agentEditScrollBy;
    pub const handleAgentEditChangesKey = app_agent_edit.handleAgentEditChangesKey;
    pub const drawAgentEditChanges = app_agent_edit.drawAgentEditChanges;
    pub const AgentEditSession = app_agent_edit.Session;
    // ---- staged terminal tool approval (M3b3) → src/app/agent_terminal.zig ----
    pub const deinitAgentTerminal = app_agent_terminal.deinitAgentTerminal;
    pub const agentTerminalPendingCount = app_agent_terminal.pendingCount;
    pub const aiAcpAction = app_ai.aiAcpAction;
    pub const aiApprovalAttention = app_ai.aiApprovalAttention;
    pub const aiTurnGrantActive = app_ai.aiTurnGrantActive;
    pub const aiFocusApproval = app_ai.aiFocusApproval;
    pub const aiAgentTerminalAllow = app_ai.aiAgentTerminalAllow;
    pub const aiAgentTerminalDeny = app_ai.aiAgentTerminalDeny;
    pub const drainTerminal = app_ai.drainTerminal;
    pub const AgentTerminalSession = app_agent_terminal.Session;
    // ---- render → src/app/render.zig ----
    pub const tabBarRows = @import("app/render.zig").tabBarRows;
    pub const editorContentTop = @import("app/render.zig").editorContentTop;
    pub const editorContentRows = @import("app/render.zig").editorContentRows;
    pub const drawEditorFocusFrame = @import("app/render.zig").drawEditorFocusFrame;
    pub const contentTop = @import("app/render.zig").contentTop;
    pub const navigatorMode = @import("app/render.zig").navigatorMode;
    pub const contentCol = @import("app/render.zig").contentCol;
    pub const editorAreaWidth = @import("app/render.zig").editorAreaWidth;
    pub const navigatorBodyTop = @import("app/render.zig").navigatorBodyTop;
    pub const navigatorPeekActive = @import("app/render.zig").navigatorPeekActive;
    pub const gutterWidth = @import("app/render.zig").gutterWidth;
    pub const gutterWidthFor = @import("app/render.zig").gutterWidthFor;
    pub const lineCellCol = @import("app/render.zig").lineCellCol;
    pub const textWidth = @import("app/render.zig").textWidth;
    pub const utf16Column = @import("app/render.zig").utf16Column;
    pub const byteColumnFromUtf16 = @import("app/render.zig").byteColumnFromUtf16;
    pub const screenCellCol = @import("app/render.zig").screenCellCol;
    pub const lineDisplayRows = @import("app/render.zig").lineDisplayRows;
    pub const focusedScreenPos = @import("app/render.zig").focusedScreenPos;
    pub const ScreenPos = @import("app/render.zig").ScreenPos;
    pub const isBlankLine = @import("app/render.zig").isBlankLine;
    pub const lineIndentLevels = @import("app/render.zig").lineIndentLevels;
    pub const blankContextLevels = @import("app/render.zig").blankContextLevels;
    pub const renderWindowLines = @import("app/render.zig").renderWindowLines;
    pub const hoverFenceSegs = @import("app/render.zig").hoverFenceSegs;
    pub const hoverCodeLineSegs = @import("app/render.zig").hoverCodeLineSegs;
    pub const hoverLineSegs = @import("app/render.zig").hoverLineSegs;
    pub const drawStatusChrome = @import("app/render.zig").drawStatusChrome;
    pub const drawBufferTabPlan = @import("app/render.zig").drawBufferTabPlan;
    pub const render = @import("app/render.zig").render;
    pub const blameHoldActive = @import("app/render.zig").blameHoldActive;
    pub const gitHoldActive = @import("app/render.zig").gitHoldActive;
    pub const scopeAnimActive = @import("app/render.zig").scopeAnimActive;
    pub const reviewFlashActive = @import("app/render.zig").reviewFlashActive;
    pub const animationActive = @import("app/render.zig").animationActive;
    pub const run = @import("app/render.zig").run;
    pub const filetree_width = @import("app/render.zig").filetree_width;
    pub const TabSort = @import("app/render.zig").TabSort;
};
