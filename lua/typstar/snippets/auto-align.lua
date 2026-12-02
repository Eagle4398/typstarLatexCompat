local helper = require('typstar.autosnippets')
local ls = require('luasnip')
local tp = require('typstar.autosnippets')
local in_math = tp.in_math
local i = ls.insert_node
local ops1 = { '<==>', '==>', '<==', 'and', 'or' }
local ops2 = { '>=', '<=', '=' }
local ops = { '&' }
for _, op in ipairs(ops1) do
    table.insert(ops, op)
end
for _, op in ipairs(ops2) do
    table.insert(ops, op)
end

local OPAQUE_NODE_TYPES = {
    group = true,
    call = true,
    apply = true,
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
--- (group, call, apply). Optionally prunes subtrees outside [start_pos, end_pos).
--- Stops early if `visitor` returns true.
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
                    if child:child_count() > 0 then
                        if walk_shallow(child, visitor, opts) then return true end
                    end
                end
            end
        end
    end
    return false
end

--- Find the enclosing linebreak/container boundaries for a segment relative to cursor.
--- segment_offset = 0 returns the current segment; -1 returns the previous segment.
---@param root TSNode
---@param cursor integer[] 0-indexed { row, col }
---@param segment_offset integer
---@return TSNode?, TSNode?
local function get_segment_boundaries(root, cursor, segment_offset)
    ---@type TSNode?, TSNode?, TSNode?
    local prev2, prev1, next1 = nil, nil, nil

    walk_shallow(root, function(child, sr, sc)
        if pos_gt(sr, sc, cursor[1], cursor[2]) then
            if segment_offset < 0 then return true end
            if child:type() == 'linebreak' then
                next1 = child
                return true
            end
            return false
        end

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

---@param container TSNode
---@param start_boundary TSNode
---@param end_boundary TSNode
---@return integer[], integer[]
local function segment_bounds_to_positions(container, start_boundary, end_boundary)
    local a_sr, a_sc, a_er, a_ec = start_boundary:range()
    local start_pos = (start_boundary == container) and { a_sr, a_sc + 1 } or { a_er, a_ec }

    local b_sr, b_sc, b_er, b_ec = end_boundary:range()
    local end_pos = (end_boundary == container) and { b_er, math.max(0, b_ec - 1) } or { b_sr, b_sc }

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
---@field start_boundary TSNode
---@field end_boundary TSNode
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
    local start_boundary, end_boundary = get_segment_boundaries(root, cursor, segment_offset)
    if not start_boundary or not end_boundary then return nil end

    local start_pos, end_pos = segment_bounds_to_positions(root, start_boundary, end_boundary)

    ---@type SegmentNode[]
    local nodes = {}
    walk_shallow(root, function(child, sr, sc, er, ec)
        if child:child_count() == 0 then
            table.insert(nodes, {
                node = child,
                text = vim.treesitter.get_node_text(child, bufnr),
                sr = sr,
                sc = sc,
                er = er,
                ec = ec,
            })
        end
    end, { start_pos = start_pos, end_pos = end_pos })

    return {
        bufnr = bufnr,
        container = root,
        start_boundary = start_boundary,
        end_boundary = end_boundary,
        start_pos = start_pos,
        end_pos = end_pos,
        nodes = nodes,
    }
end

-- requires a complete list of operators
local function max_match_from_ops(txt, ops, sorted_ops)
    if not sorted_ops then
        sorted_ops = {}
        if ops then
            for _, v in ipairs(ops) do
                table.insert(sorted_ops, v)
            end
            table.sort(sorted_ops, function(a, b) return #a > #b end)
        end
    end
    local results = {}
    local matched_mask = {}
    for j = 1, #txt do
        matched_mask[j] = false
    end
    for _, op in ipairs(sorted_ops) do
        local start_search = 1
        while true do
            local idx = txt:find(op, start_search, true)
            if not idx then break end

            local already_matched = false
            for pos = idx, idx + #op - 1 do
                if matched_mask[pos] then
                    already_matched = true
                    break
                end
            end

            if not already_matched then
                table.insert(results, { op, (idx - 1) })
                -- Claim characters to prevent shorter operators from matching same spot.
                for pos = idx, idx + #op - 1 do
                    matched_mask[pos] = true
                end
            end
            start_search = idx + 1
        end
    end
    return results
end

---@return { results: table, start_boundary: TSNode?, end_boundary: TSNode?, container: TSNode? }
local function collect_ops_between_last_breaks(target_ops)
    local ctx = get_segment_context({ segment_offset = -1 })
    if not ctx then return { results = {}, start_boundary = nil, end_boundary = nil, container = nil } end

    -- Sort operators by length descending for maximal matching
    local sorted_ops = {}
    for _, v in ipairs(target_ops) do
        table.insert(sorted_ops, v)
    end
    table.sort(sorted_ops, function(a, b) return #a > #b end)

    local results = {}
    for _, seg_node in ipairs(ctx.nodes) do
        local matches = max_match_from_ops(seg_node.text, nil, sorted_ops)
        for _, match in ipairs(matches) do
            table.insert(results, { match[1], seg_node.sr, seg_node.sc + match[2] })
        end
    end

    return {
        results = results,
        start_boundary = ctx.start_boundary,
        end_boundary = ctx.end_boundary,
        container = ctx.container,
    }
end

return {
    helper.snip('(\\S)\\s+ali', '<> \\\n <> & <>', { helper.cap(1), i(1, '='), tp.visual(2) }, in_math, nil, {
        wordTrig = false,
        callbacks = {
            [1] = {
                post = function(snippet)
                    local root = snippet.parent
                    local first_node = root.insert_nodes and root.insert_nodes[1]
                    local scan_result = collect_ops_between_last_breaks(ops)
                    local ops_in_segment = scan_result.results
                    local start_bound = scan_result.start_boundary

                    -- If an ampersand already exists in this segment, we don't need to add another.
                    local has_amp = false
                    for _, a in ipairs(ops_in_segment) do
                        if a[1] == '&' then
                            has_amp = true
                            break
                        end
                    end

                    if has_amp then return end

                    -- Determine alignment target based on the snippet's first input value.
                    local first_val = first_node:get_text()[1]
                    local op_match = max_match_from_ops(first_val, ops)
                    if op_match and op_match[1] then first_val = op_match[1][1] end
                    local target = nil

                    local function is_in(val, list)
                        for _, v in ipairs(list) do
                            if v == val then return true end
                        end
                        return false
                    end

                    -- Alignment Strategy:
                    if is_in(first_val, ops1) then
                        -- For CHAINS (ops1), we align to the FIRST operator of that type.
                        for _, a in ipairs(ops_in_segment) do
                            if is_in(a[1], ops1) then
                                target = a
                                break
                            end
                        end
                    else
                        -- For INEQUALITIES (ops2) or defaults, we align to the LAST operator.
                        for i = #ops_in_segment, 1, -1 do
                            local a = ops_in_segment[i]
                            if is_in(a[1], ops2) then
                                target = a
                                break
                            end
                        end
                    end

                    local row, column, line, outline

                    if target then
                        -- We found an operator to align with.
                        row = target[2]
                        column = target[3] + #target[1] -- Place ampersand AFTER the operator.
                        line = vim.api.nvim_buf_get_lines(0, row, row + 1, false)[1]
                        outline = line:sub(1, column) .. ' &' .. line:sub(column + 1)
                    elseif start_bound then
                        -- Fallback: No operators found. Align to the first symbol in the segment.
                        local sr, sc, er, ec = start_bound:range()
                        local eb = scan_result.end_boundary
                        if not eb then return end
                        local br, bc = eb:range()

                        -- Determine the row/col where the actual mathematical content starts.
                        -- If bounded by the container itself (math or group), skip the header char (e.g. '$' or '(').
                        -- If bounded by a linebreak, skip the '\'.
                        local is_container = (start_bound == scan_result.container)
                        local start_row = is_container and sr or er
                        local start_col = is_container and sc + 1 or ec

                        for r = start_row, br do
                            local l = vim.api.nvim_buf_get_lines(0, r, r + 1, false)[1]
                            if l then
                                -- Skip the boundary itself if we are on its line.
                                local search_from = (r == start_row) and start_col + 1 or 1
                                local sub = l:sub(search_from)
                                local first_char_rel = sub:find('%S') -- Find first non-whitespace character.
                                if first_char_rel then
                                    row = r
                                    column = search_from + first_char_rel - 1
                                    line = l
                                    -- Prepend '& ' before the first symbol.
                                    outline = l:sub(1, column - 1) .. '& ' .. l:sub(column)
                                    break
                                end
                            end
                        end
                    end

                    -- Final Buffer Modification
                    if outline and row then
                        vim.defer_fn(function() vim.api.nvim_buf_set_lines(0, row, row + 1, false, { outline }) end, 1)
                    end
                end,
            },
        },
    }),
}
