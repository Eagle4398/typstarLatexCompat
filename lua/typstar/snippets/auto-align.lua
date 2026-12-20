local config = require('typstar.config')
local helper = require('typstar.autosnippets')
local ls = require('luasnip')
local tp = require('typstar.autosnippets')
local in_math = tp.in_math
local i = ls.insert_node
local t = ls.text_node
local d = ls.dynamic_node
local sn = ls.snippet_node

---@class OpClass
---@field ops string[]
---@field attach_to_last boolean

---@type OpClass[]
local DEFAULT_OP_CLASSES = {
    {
        ops = { '<==>', '==>', '<==', 'arrow.l.r', 'arrow.r', 'arrow.l' },
        attach_to_last = false,
    },
    { ops = { 'and', 'or', 'xor' }, attach_to_last = false },
    { ops = { '>=', '<=', '=' }, attach_to_last = true },
    { ops = { '+', '-', 'plus', 'minus', 'dot' }, attach_to_last = false },
}

---@return OpClass[]
local function get_op_classes()
    local aa = config.config and config.config.auto_align
    if aa and aa.op_classes and #aa.op_classes > 0 then return aa.op_classes end
    return DEFAULT_OP_CLASSES
end

---@param op_classes OpClass[]
---@return string[]
local function flatten_op_classes(op_classes)
    local all = {}
    for _, cls in ipairs(op_classes) do
        for _, op in ipairs(cls.ops) do
            table.insert(all, op)
        end
    end
    return all
end

---@param val string?
---@param list string[]
---@return boolean
local function is_in_list(val, list)
    for _, v in ipairs(list) do
        if v == val then return true end
    end
    return false
end

---@param op string?
---@param op_classes OpClass[]
---@return integer?, OpClass?
local function find_op_class(op, op_classes)
    for precedence, cls in ipairs(op_classes) do
        if is_in_list(op, cls.ops) then return precedence, cls end
    end
    return nil, nil
end

local OPAQUE_NODE_TYPES = {
    group = true,
    call = true,
    apply = true,
}

-- Composite nodes that represent a single dotted symbol (e.g. `arrow.r.double`).
local ATOMIC_NODE_TYPES = {
    field = true,
}

local function pos_le(r1, c1, r2, c2) return r1 < r2 or (r1 == r2 and c1 <= c2) end
local function pos_gt(r1, c1, r2, c2) return r1 > r2 or (r1 == r2 and c1 > c2) end
local function pos_ge(r1, c1, r2, c2) return r1 > r2 or (r1 == r2 and c1 >= c2) end

-- returns the node that should be aligned relative to from the current cursor
---@param bufnr integer
---@param cursor integer[] 0-indexed { row, col }
---@return TSNode?
local function get_root_node(bufnr, cursor)
    local node = vim.treesitter.get_node({ bufnr = bufnr, pos = cursor })

    -- going up recursively
    while node do
        local type = node:type()
        if type == 'math' then return node end

        -- the only case I've seen where alignment is supported within a TS-group
        -- is if it's a subscript group. This is the way to check if it's a subscript
        -- group.
        if type == 'group' then
            local parent = node:parent()
            if parent then
                local sub_nodes = parent:field('sub')
                for _, sub in ipairs(sub_nodes) do
                    if sub == node then return node end
                end
            end
        elseif type == 'call' then
            return node
        end

        -- TODO: other TS-types where internal alignment in math) is supported?

        node = node:parent()
    end
    return nil
end

--- Walk children of `node` in-order without recursing into opaque subgroups
--- (group, call, apply) or inside atomic dotted-symbol nodes (field).
--- Pre-filters TS nodes by opaque/atomic rules and optional [start_pos, end_pos) range
--- before invoking `visitor` so only relevant TS elements are checked.
--- `visitor` may perform mutable state operations (e.g. collecting nodes or tracking
--- a sliding window); returning `true` short-circuits the walk early.
---@param node TSNode
---@param visitor fun(child: TSNode, sr: integer, sc: integer, er: integer, ec: integer): boolean?
---@param opts? { start_pos?: integer[], end_pos?: integer[] }
---@return boolean stopped
local function walk_shallow(node, visitor, opts)
    opts = opts or {}
    local start_pos = opts.start_pos
    local end_pos = opts.end_pos

    local count = node:child_count()
    for idx = 0, count - 1 do
        local child = node:child(idx)
        if child then
            local sr, sc, er, ec = child:range()
            if end_pos and pos_ge(sr, sc, end_pos[1], end_pos[2]) then return true end
            if not (start_pos and pos_le(er, ec, start_pos[1], start_pos[2])) then
                if not OPAQUE_NODE_TYPES[child:type()] then
                    if visitor(child, sr, sc, er, ec) then return true end
                    if not ATOMIC_NODE_TYPES[child:type()] and child:child_count() > 0 then
                        if walk_shallow(child, visitor, opts) then return true end
                    end
                end
            end
        end
    end
    return false
end

--- Find the enclosing linebreak/container nodes for a segment relative to cursor.
--- segment_offset = 0 returns the current segment; -1 returns the previous segment.
---@param root TSNode
---@param cursor integer[] 0-indexed { row, col }
---@param segment_offset integer
---@return TSNode?, TSNode?
local function get_segment_boundaries(root, cursor, segment_offset)
    ---@type TSNode?, TSNode?, TSNode?
    local prev2, prev1, next1 = nil, nil, nil

    walk_shallow(root, function(child, sr, sc)
        if pos_ge(sr, sc, cursor[1], cursor[2]) then
            if segment_offset < 0 then return true end
            if child:type() == 'linebreak' then
                next1 = child
                return true
            end
            return false
        end

        -- Sliding window over all top-level linebreaks from the beginning of the container.
        if child:type() == 'linebreak' then
            prev2 = prev1
            prev1 = child
        end
        return false
    end)

    if segment_offset < 0 then
        if not prev1 then return nil, nil end
        return prev2 or root, prev1
    end
    return prev1 or root, next1 or root
end

--- Convert segment boundary nodes into inner 0-indexed [start_pos, end_pos) buffer positions.
--- Container delimiters (e.g. opening/closing `$` or `(` / `)`) sit on the container's outer
--- range edges; stepping one column inward (+1 on start, -1 on end) prevents the opening or
--- closing `$` from being mis-indexed as segment content and having `&` inserted at the wrong spot.
---@param container TSNode
---@param start_node TSNode
---@param end_node TSNode
---@return integer[], integer[]
local function segment_bounds_to_positions(container, start_node, end_node)
    local a_sr, a_sc, a_er, a_ec = start_node:range()
    local start_pos = (start_node == container) and { a_sr, a_sc + 1 } or { a_er, a_ec }

    local b_sr, b_sc, b_er, b_ec = end_node:range()
    local end_pos = (end_node == container) and { b_er, math.max(0, b_ec - 1) } or { b_sr, b_sc }

    return start_pos, end_pos
end

---@class SegmentNode
---@field node TSNode
---@field text string
---@field sr integer
---@field sc integer
---@field er integer
---@field ec integer

---@class SegmentContext
---@field bufnr integer
---@field container TSNode
---@field start_node TSNode
---@field end_node TSNode
---@field start_pos integer[]
---@field end_pos integer[]
---@field nodes SegmentNode[]

--- Return the shallow TS leaf nodes and buffer bounds for the current (offset=0)
--- or previous (offset=-1) math segment relative to the cursor.
---@param opts? { bufnr?: integer, cursor?: integer[], segment_offset?: integer }
---@return SegmentContext?
local function get_segment_context(opts)
    opts = opts or {}
    local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
    local parser = vim.treesitter.get_parser(bufnr)
    if not parser then return nil end
    parser:parse()

    local cursor = opts.cursor
    if not cursor then
        local cursor_row, cursor_col = unpack(vim.api.nvim_win_get_cursor(0))
        cursor = { cursor_row - 1, cursor_col }
    end

    local root = get_root_node(bufnr, cursor)
    if not root then return nil end

    local segment_offset = opts.segment_offset or 0
    local start_node, end_node = get_segment_boundaries(root, cursor, segment_offset)
    if not start_node or not end_node then return nil end

    local start_pos, end_pos = segment_bounds_to_positions(root, start_node, end_node)

    -- Collect leaf (and atomic field) nodes within segment.
    -- Typst tree-sitter emits each '&' as its own `align` leaf, so coalesce
    -- directly contiguous '&' leaves into a single chunk ('&&', '&&&', ...).
    ---@type SegmentNode[]
    local nodes = {}
    walk_shallow(root, function(child, sr, sc, er, ec)
        if child:child_count() == 0 or ATOMIC_NODE_TYPES[child:type()] then
            local text = vim.treesitter.get_node_text(child, bufnr)
            local prev = nodes[#nodes]
            if text == '&' and prev and prev.text:match('^&+$') and prev.er == sr and prev.ec == sc then
                prev.text = prev.text .. '&'
                prev.er = er
                prev.ec = ec
            else
                table.insert(nodes, {
                    node = child,
                    text = text,
                    sr = sr,
                    sc = sc,
                    er = er,
                    ec = ec,
                })
            end
        end
    end, { start_pos = start_pos, end_pos = end_pos })

    return {
        bufnr = bufnr,
        container = root,
        start_node = start_node,
        end_node = end_node,
        start_pos = start_pos,
        end_pos = end_pos,
        nodes = nodes,
    }
end

---@param op_list string[]
---@return string[]
local function sort_ops_desc(op_list)
    local sorted = {}
    for _, v in ipairs(op_list) do
        table.insert(sorted, v)
    end
    table.sort(sorted, function(a, b) return #a > #b end)
    return sorted
end

--- Check whether `txt` starts with `op` at a clean token boundary:
---   - Exact match (`txt == op`), e.g. `"or"`, `"<==>"`
---   - Symbol operator prefix (non-word last char like `=`, `+`, `<==>`)
---   - Dotted Typst variant after a word operator (e.g. `"plus"` in `"plus.minus"`)
---   - Whitespace after a word operator (e.g. `"and "` from snippet expansion)
--- Rejects partial word prefixes such as `"or"` inside `"order"`.
---@param txt string
---@param op string
---@return boolean
local function starts_with_op(txt, op)
    if txt:sub(1, #op) ~= op then return false end
    if #txt == #op then return true end

    local is_word_op = op:sub(-1):match('[%w_]') ~= nil
    if not is_word_op then return true end

    local after_op = txt:sub(#op + 1, #op + 1)
    return after_op == '.' or after_op:match('%s') ~= nil
end

--- Return the longest operator from `sorted_ops` that `txt` starts with.
---@param txt string
---@param op_list? string[]
---@param sorted_ops? string[] Pre-sorted longest-first operator list (avoids re-sorting)
---@return string?
local function match_max_prefix_op(txt, op_list, sorted_ops)
    if not sorted_ops then sorted_ops = op_list and sort_ops_desc(op_list) or {} end
    for _, op in ipairs(sorted_ops) do
        if starts_with_op(txt, op) then return op end
    end
    return nil
end

---@class AttachSlot
---@field kind 'prepend' | 'after_op'
---@field op string?
---@field text string?
---@field row integer 0-indexed buffer row
---@field col integer 0-indexed start column
---@field end_col integer 0-indexed end column (exclusive)

--- Extract all operator match locations from a segment context in document order.
--- Matches each TS token's text by maximal prefix so longer operators (`<==>`) win
--- over shorter prefixes (`<==`, `=`) and dotted variants (`arrow.r.double`, `plus.minus`)
--- attach after the full token (`seg_node.ec`).
---@param ctx SegmentContext
---@param op_list string[]
---@return AttachSlot[]
local function get_op_locations(ctx, op_list)
    local sorted_ops = sort_ops_desc(op_list)
    ---@type AttachSlot[]
    local locations = {}

    for _, seg_node in ipairs(ctx.nodes) do
        local op = match_max_prefix_op(seg_node.text, nil, sorted_ops)
        if op then
            table.insert(locations, {
                kind = 'after_op',
                op = op,
                text = seg_node.text,
                row = seg_node.sr,
                col = seg_node.sc,
                end_col = seg_node.ec,
            })
        end
    end

    return locations
end

--- Get absolute buffer position (AttachSlot) before the leading non-whitespace
--- character in the segment (not directly transparent within TS).
---@param ctx SegmentContext
---@return AttachSlot?
local function get_prepend_location(ctx)
    local start_row, start_col = ctx.start_pos[1], ctx.start_pos[2]
    local end_row, end_col = ctx.end_pos[1], ctx.end_pos[2]

    for r = start_row, end_row do
        local line = vim.api.nvim_buf_get_lines(ctx.bufnr, r, r + 1, false)[1]
        if line then
            local search_from = (r == start_row) and (start_col + 1) or 1
            local search_to = (r == end_row) and end_col or #line
            if search_from <= search_to then
                local sub = line:sub(search_from, search_to)
                local first_char_rel = sub:find('%S')
                if first_char_rel then
                    local col = search_from + first_char_rel - 2
                    return {
                        kind = 'prepend',
                        op = nil,
                        row = r,
                        col = col,
                        end_col = col,
                    }
                end
            end
        end
    end
    return nil
end

--- Return all valid ampersand attach slots for a segment in left-to-right order,
--- starting with the line-prepend slot followed by each matched operator slot.
---@param ctx SegmentContext
---@param op_list string[]
---@return AttachSlot[]
local function get_attach_slots(ctx, op_list)
    ---@type AttachSlot[]
    local slots = {}
    local prepend = get_prepend_location(ctx)
    if prepend then table.insert(slots, prepend) end
    for _, loc in ipairs(get_op_locations(ctx, op_list)) do
        table.insert(slots, loc)
    end
    return slots
end

local AMPERSAND_OPS = { '&', '&&', '&&&' }

--- Find all existing ampersand chunks ('&', '&&', '&&&', ...) in a segment.
---@param ctx SegmentContext
---@return AttachSlot[]
local function find_ampersands(ctx) return get_op_locations(ctx, AMPERSAND_OPS) end

---@class AttachOpts
---@field defer? boolean
---@field text? string

--- Edit the buffer to insert an ampersand chunk (default `'&'`) at the given AttachSlot.
---@param bufnr integer
---@param slot AttachSlot
---@param opts? AttachOpts
---@return boolean
local function attach_ampersand(bufnr, slot, opts)
    local line = vim.api.nvim_buf_get_lines(bufnr, slot.row, slot.row + 1, false)[1]
    if not line then return false end

    local amp_text = (opts and opts.text) or '&'
    local outline
    if slot.kind == 'after_op' then
        outline = line:sub(1, slot.end_col) .. ' ' .. amp_text .. line:sub(slot.end_col + 1)
    else
        outline = line:sub(1, slot.col) .. amp_text .. ' ' .. line:sub(slot.col + 1)
    end

    local function apply() vim.api.nvim_buf_set_lines(bufnr, slot.row, slot.row + 1, false, { outline }) end

    if opts and opts.defer then
        vim.defer_fn(apply, 1)
    else
        apply()
    end
    return true
end

--- Edit the buffer to insert '&' at `slots[index]`.
---@param bufnr integer
---@param slots AttachSlot[]
---@param index integer
---@param opts? AttachOpts
---@return boolean
local function attach_ampersand_at(bufnr, slots, index, opts)
    local slot = slots[index]
    if not slot then return false end
    return attach_ampersand(bufnr, slot, opts)
end

--- Edit the buffer to remove an existing ampersand chunk while preserving indentation and spacing.
---@param bufnr integer
---@param amp AttachSlot
---@return boolean
local function remove_ampersand(bufnr, amp)
    local line = vim.api.nvim_buf_get_lines(bufnr, amp.row, amp.row + 1, false)[1]
    if not line then return false end

    local col = amp.col
    local end_col = amp.end_col or (col + 1)
    local before = line:sub(1, col)
    local after = line:sub(end_col + 1)
    local prev_is_space = col > 0 and line:sub(col, col) == ' '
    local next_is_space = line:sub(end_col + 1, end_col + 1) == ' '

    local outline
    if prev_is_space and next_is_space then
        if before:match('^%s*$') then
            outline = before .. after:sub(2)
        else
            outline = before:sub(1, -2) .. after
        end
    elseif col == 0 and next_is_space then
        outline = after:sub(2)
    else
        outline = before .. after
    end

    vim.api.nvim_buf_set_lines(bufnr, amp.row, amp.row + 1, false, { outline })
    return true
end

--- Choose which attach slot index to align to given the triggering operator text
--- and ordered operator precedence classes (highest precedence first).
--- Scans forward or backward depending on the matched class's `attach_to_last` flag,
--- falling back to the prepend slot if no operator class or operator matches.
---@param slots AttachSlot[]
---@param trigger_text string
---@param op_classes OpClass[]
---@return integer?
local function choose_attach_slot_index(slots, trigger_text, op_classes)
    if #slots == 0 or #op_classes == 0 then return nil end

    local all_ops = flatten_op_classes(op_classes)
    local trimmed = trigger_text:match('^%s*(.-)%s*$') or ''
    local trigger_op = match_max_prefix_op(trimmed, all_ops) or trimmed

    local _, op_class = find_op_class(trigger_op, op_classes)
    if op_class then
        local from, to, step = 1, #slots, 1
        if op_class.attach_to_last then
            from, to, step = #slots, 1, -1
        end
        for idx = from, to, step do
            local slot = slots[idx]
            if slot.kind == 'after_op' and is_in_list(slot.op, op_class.ops) then return idx end
        end
    end

    if slots[1] and slots[1].kind == 'prepend' then return 1 end
    return nil
end

--- Align the previous segment relative to the cursor based on `trigger_text`.
---@param trigger_text string
---@param opts? AttachOpts
---@return boolean
local function align_previous_segment(trigger_text, opts)
    local ctx = get_segment_context({ segment_offset = -1 })
    if not ctx or #find_ampersands(ctx) > 0 then return false end

    local op_classes = get_op_classes()
    local slots = get_attach_slots(ctx, flatten_op_classes(op_classes))
    local slot_idx = choose_attach_slot_index(slots, trigger_text, op_classes)
    if not slot_idx then return false end

    return attach_ampersand_at(ctx.bufnr, slots, slot_idx, opts)
end

---@param bufnr integer
---@param r1 integer
---@param c1 integer
---@param r2 integer
---@param c2 integer
---@return boolean
local function is_only_whitespace_between(bufnr, r1, c1, r2, c2)
    if pos_gt(r1, c1, r2, c2) then return false end
    local lines = vim.api.nvim_buf_get_text(bufnr, r1, c1, r2, c2, {})
    for _, line in ipairs(lines) do
        if not line:match('^%s*$') then return false end
    end
    return true
end

--- Return valid attach slots for moving an ampersand chunk.
--- When `left_amp` is present (another ampersand chunk sits to the left),
--- movement is bounded on the left by `left_amp` itself followed by operator
--- slots strictly after `left_amp`. Otherwise all attach slots in the segment
--- (starting with prepend) are valid.
---@param ctx SegmentContext
---@param op_list string[]
---@param left_amp? AttachSlot
---@return AttachSlot[]
local function get_move_slots(ctx, op_list, left_amp)
    if not left_amp then return get_attach_slots(ctx, op_list) end

    ---@type AttachSlot[]
    local slots = { left_amp }
    for _, loc in ipairs(get_op_locations(ctx, op_list)) do
        if pos_ge(loc.row, loc.col, left_amp.row, left_amp.end_col) then table.insert(slots, loc) end
    end
    return slots
end

--- Determine the target slot index when moving `amp` left (dir < 0) or right (dir > 0)
--- across all attach slots in the segment, ignoring operator precedence classes.
---@param bufnr integer
---@param amp AttachSlot
---@param slots AttachSlot[]
---@param dir integer -1 for left, 1 for right
---@return integer?
local function resolve_move_target_index(bufnr, amp, slots, dir)
    if #slots == 0 or dir == 0 then return nil end
    local step = dir < 0 and -1 or 1

    for idx, slot in ipairs(slots) do
        local at_slot
        if slot.kind == 'prepend' then
            at_slot = (amp.row == slot.row and amp.col == slot.col)
        else
            at_slot = pos_le(slot.row, slot.end_col, amp.row, amp.col)
                and is_only_whitespace_between(bufnr, slot.row, slot.end_col, amp.row, amp.col)
        end

        if at_slot then
            local target_idx = idx + step
            if target_idx < 1 or target_idx > #slots then return nil end
            return target_idx
        end
    end

    -- Ampersand is between slots (e.g. manually placed): snap to adjacent slot in `step` direction.
    local left_idx = nil
    for idx, slot in ipairs(slots) do
        if pos_le(slot.row, slot.end_col, amp.row, amp.col) then
            left_idx = idx
        else
            break
        end
    end

    if step < 0 then return left_idx end
    local right_idx = (left_idx or 0) + 1
    if right_idx <= #slots then return right_idx end
    return nil
end

---@class MoveAmpersandOpts
---@field bufnr? integer
---@field cursor? integer[]
---@field segment_offset? integer

--- Move the rightmost ampersand chunk in the current (or offset) segment one attach slot
--- left (dir < 0) or right (dir > 0), ignoring operator precedence classes.
--- When multiple ampersand chunks exist in the segment, movement stops at the preceding chunk.
---@param dir integer
---@param opts? MoveAmpersandOpts
---@return boolean
local function move_ampersand(dir, opts)
    opts = opts or {}
    local ctx = get_segment_context({
        bufnr = opts.bufnr,
        cursor = opts.cursor,
        segment_offset = opts.segment_offset or 0,
    })
    if not ctx then return false end

    local amps = find_ampersands(ctx)
    if #amps == 0 then return false end

    local amp = amps[#amps]
    local left_amp = #amps >= 2 and amps[#amps - 1] or nil

    local all_ops = flatten_op_classes(get_op_classes())
    local slots = get_move_slots(ctx, all_ops, left_amp)
    local target_idx = resolve_move_target_index(ctx.bufnr, amp, slots, dir)
    if not target_idx then return false end

    remove_ampersand(ctx.bufnr, amp)

    local probe_cursor = { amp.row, math.max(0, amp.col - 1) }
    local ctx_after = get_segment_context({ bufnr = ctx.bufnr, cursor = probe_cursor, segment_offset = 0 })
    if not ctx_after then return false end

    local amps_after = find_ampersands(ctx_after)
    local left_amp_after = #amps_after >= 1 and amps_after[#amps_after] or nil
    local slots_after = get_move_slots(ctx_after, all_ops, left_amp_after)
    return attach_ampersand_at(ctx_after.bufnr, slots_after, target_idx, { text = amp.text or amp.op })
end

---@param opts? MoveAmpersandOpts
---@return boolean
local function move_ampersand_left(opts) return move_ampersand(-1, opts) end

---@param opts? MoveAmpersandOpts
---@return boolean
local function move_ampersand_right(opts) return move_ampersand(1, opts) end

---@param opts? MoveAmpersandOpts
---@return boolean
local function move_prev_ampersand_left(opts)
    return move_ampersand(-1, vim.tbl_extend('force', opts or {}, { segment_offset = -1 }))
end

---@param opts? MoveAmpersandOpts
---@return boolean
local function move_prev_ampersand_right(opts)
    return move_ampersand(1, vim.tbl_extend('force', opts or {}, { segment_offset = -1 }))
end

--- Build the ampersand tail of the `ali` snippet from the triggering segment's
--- existing ampersand chunks (e.g. `&& ... & ...` -> ` && <i(1)> & <visual(2)>`).
--- Falls back to a single ` & <visual(1)>` when no ampersands exist yet.
--- Note: LuaSnip evaluates this dynamic node while the cursor is at the snippet's
--- start position (on `cap(1)`). Stepping past `cap(1)` onto the space before the
--- newly inserted `\` ensures a trailing closing delimiter like `)` in `sqrt(...)`
--- resolves to the enclosing container rather than the `call`/`group` node itself.
---@param _ any
---@param parent table
---@return table
local function build_align_tail(_, parent)
    local cursor_row, cursor_col = unpack(vim.api.nvim_win_get_cursor(0))
    local cap = parent and parent.captures and parent.captures[1] or ''
    local ctx = get_segment_context({
        cursor = { cursor_row - 1, cursor_col + #cap },
        segment_offset = 0,
    })
    local amps = ctx and find_ampersands(ctx) or {}
    if #amps == 0 then return sn(nil, { t(' & '), tp.visual(1) }) end

    local nodes = {}
    for idx, amp in ipairs(amps) do
        table.insert(nodes, t(' ' .. (amp.text or amp.op or '&') .. ' '))
        if idx == #amps then
            table.insert(nodes, tp.visual(idx))
        else
            table.insert(nodes, i(idx))
        end
    end
    return sn(nil, nodes)
end

local M = {
    helper.snip(
        '(\\S)\\s+ali',
        '<> \\\n<><>',
        { helper.cap(1), i(1, '='), d(2, build_align_tail, {}) },
        in_math,
        nil,
        {
            wordTrig = false,
            callbacks = {
                [1] = {
                    post = function(snippet)
                        local root = snippet.parent
                        local first_node = root.insert_nodes and root.insert_nodes[1]
                        local trigger_text = first_node and first_node:get_text()[1] or ''
                        align_previous_segment(trigger_text, { defer = true })
                    end,
                },
            },
        }
    ),
}

M.get_op_classes = get_op_classes
M.get_segment_context = get_segment_context
M.get_op_locations = get_op_locations
M.get_prepend_location = get_prepend_location
M.get_attach_slots = get_attach_slots
M.find_ampersands = find_ampersands
M.choose_attach_slot_index = choose_attach_slot_index
M.attach_ampersand = attach_ampersand
M.attach_ampersand_at = attach_ampersand_at
M.remove_ampersand = remove_ampersand
M.align_previous_segment = align_previous_segment
M.move_ampersand = move_ampersand
M.move_ampersand_left = move_ampersand_left
M.move_ampersand_right = move_ampersand_right
M.move_prev_ampersand_left = move_prev_ampersand_left
M.move_prev_ampersand_right = move_prev_ampersand_right

return M
