local helper = require('tests.helper'):setup()

-- ============================================================
-- auto-align.lua snippet tests
-- Trigger: (\S)\s+ali (wordTrig=false, math mode only)
-- Expansion: {cap} \\\n{insert="="} & {visual}
-- Post-expand callback: finds alignment target via treesitter,
--    inserts & at correct position in multi-line math.
-- ============================================================

helper:add_cases('auto_align_basic', {
    ['expand_eq'] = function() helper:test_snip_math('= ali', '= \\\n= & ') end,
    ['expand_one_space'] = function() helper:test_snip_math('< ali', '< \\\n= & ') end,
})

-- markup noexpand
helper:add_cases('auto_align_context', {
    ['no_expand_in_markup'] = function() helper:test_snip('= ali') end,
    ['no_expand_no_operator'] = function() helper:test_snip_math('ali') end,
})

local function ali_wrapper(string1, string2, changeop)
    return function()
        helper:set_buffer(string1)
        helper.child.bo.filetype = 'typst'
        helper.child.cmd('startinsert')
        helper.child.cmd('lua vim.treesitter.get_parser():parse()')

        local input = ' ali'
        for i = 1, #input do
            pcall(helper.child.type_keys, 3, string.char(input:byte(i)))
        end

        if changeop then
            for i = 1, #changeop do
                pcall(helper.child.type_keys, 3, string.char(changeop:byte(i)))
            end
        end

        helper:jump()
        helper.child.cmd('lua vim.wait(20, function() return false end)')
        local buf = table.concat(helper.child.api.nvim_buf_get_lines(0, 0, -1, true), '\n')

        helper.eq(buf, string2)
    end
end

helper:add_cases('auto_align_callback', {
    ['inline-align-naive'] = ali_wrapper('$ x = a\\C $', '$ x = & a \\\n= &  $'),
    ['multiline-align-naive'] = ali_wrapper('$\\\n x = a\\C \\\n$', '$\\\n x = & a \\\n = &  \\\n$'),
    ['subscript-align'] = ali_wrapper(
        '$\\\n a = b + sum_( k = 0\\C)\\\n$',
        '$\\\n a = b + sum_( k = & 0 \\\n = & )\\\n$'
    ),
    ['subscript-align-2'] = ali_wrapper(
        '$\\\n a = b + sum_( k = 0\\C)\\\n$',
        '$\\\n a = b + sum_( & k = 0 \\\n   & )\\\n$',
        ' '
    ),
    ['and-test'] = ali_wrapper('$ x = a\\C $', '$ & x = a \\\nand  &  $', 'and'),
    ['or-test'] = ali_wrapper('$ x = a\\C $', '$ & x = a \\\nor  &  $', 'or'),
    ['iff-test'] = ali_wrapper('$ x = a\\C $', '$ & x = a \\\n<==> &  $', '<==>'),
    ['==>-test'] = ali_wrapper('$ x = a\\C $', '$ & x = a \\\n==> &  $', '==>'),

    ['multiple-operators'] = ali_wrapper(
        '$ A <==> B <==> C <==> D\\C $',
        '$ A <==> & B <==> C <==> D \\\n==> &  $',
        '==>'
    ),
    ['multiple-operators2'] = ali_wrapper('$ A = B <==> C = D\\C $', '$ A = B <==> & C = D \\\n==> &  $', '==>'),
    ['multiple-operators3'] = ali_wrapper('$ A = B <==> C = D\\C $', '$ A = B <==> C = & D \\\n= &  $'),

    ['ignore_eq_in_fun'] = ali_wrapper('$ norm(a = b)\\C $', '$ & norm(a = b) \\\n= &  $'),
    ['ignore_eq_in_grp'] = ali_wrapper('$ a_(a = b)\\C $', '$ & a_(a = b) \\\n= &  $'),
})

local function move_wrapper(initial, commands, expected)
    return function()
        helper:set_buffer(initial)
        helper.child.bo.filetype = 'typst'
        helper.child.cmd('lua vim.treesitter.get_parser():parse()')
        for _, cmd in ipairs(commands) do
            helper.child.cmd(cmd)
        end
        local buf = table.concat(helper.child.api.nvim_buf_get_lines(0, 0, -1, true), '\n')
        helper.eq(buf, expected)
    end
end

local function find_amps_wrapper(initial, expected_ops)
    return function()
        helper:set_buffer(initial)
        helper.child.bo.filetype = 'typst'
        helper.child.cmd('lua vim.treesitter.get_parser():parse()')
        local ops = helper.child.lua_get([[
            (function()
                local aa = require('typstar.snippets.auto-align')
                local ctx = aa.get_segment_context({ segment_offset = 0 })
                local amps = ctx and aa.find_ampersands(ctx) or {}
                local res = {}
                for _, amp in ipairs(amps) do
                    table.insert(res, amp.text or amp.op)
                end
                return res
            end)()
        ]])
        helper.eq(ops, expected_ops)
    end
end

helper:add_cases('auto_align_find_ampersands', {
    ['single_ampersand'] = find_amps_wrapper('$ x & = 0\\C $', { '&' }),
    ['double_and_single_chunks'] = find_amps_wrapper('$ && x^2 - 5x + 6 & = 0\\C $', { '&&', '&' }),
    ['triple_double_single_chunks'] = find_amps_wrapper('$ &&& a && b & c\\C $', { '&&&', '&&', '&' }),
    ['spaced_ampersands_stay_separate'] = find_amps_wrapper('$ && & x = 0\\C $', { '&&', '&' }),
})

helper:add_cases('auto_align_move_ampersand', {
    ['move_left_ignores_op_classes'] = move_wrapper(
        '$ A = B <==> & C = D\\C $',
        { 'TypstarAlignMoveLeft' },
        '$ A = & B <==> C = D $'
    ),
    ['move_left_to_prepend_and_clamp'] = move_wrapper(
        '$ A = & B <==> C = D\\C $',
        { 'TypstarAlignMoveLeft', 'TypstarAlignMoveLeft' },
        '$ & A = B <==> C = D $'
    ),
    ['move_right_across_all_slots_and_clamp'] = move_wrapper('$ & A = B <==> C = D\\C $', {
        'TypstarAlignMoveRight',
        'TypstarAlignMoveRight',
        'TypstarAlignMoveRight',
        'TypstarAlignMoveRight',
    }, '$ A = B <==> C = & D $'),
    ['move_right_and_left_preserves_multiline_indent'] = move_wrapper(
        '$\\\n  & x = a\\C \\\n  = & b\\\n$',
        { 'TypstarAlignMoveRight' },
        '$\\\n  x = & a \\\n  = & b\\\n$'
    ),
    ['move_left_back_to_indented_prepend'] = move_wrapper(
        '$\\\n  x = & a\\C \\\n  = & b\\\n$',
        { 'TypstarAlignMoveLeft' },
        '$\\\n  & x = a \\\n  = & b\\\n$'
    ),
    ['move_within_subscript_group'] = move_wrapper(
        '$ a = b + sum_( k = & 0\\C \\\n = & 1 ) $',
        { 'TypstarAlignMoveLeft' },
        '$ a = b + sum_( & k = 0 \\\n = & 1 ) $'
    ),
    ['move_noop_without_ampersand'] = move_wrapper('$ x = a\\C $', { 'TypstarAlignMoveRight' }, '$ x = a $'),
    ['move_manually_placed_ampersand_left'] = move_wrapper(
        '$ A = B & C = D\\C $',
        { 'TypstarAlignMoveLeft' },
        '$ A = & B C = D $'
    ),
    ['move_manually_placed_ampersand_right'] = move_wrapper(
        '$ A = B & C = D\\C $',
        { 'TypstarAlignMoveRight' },
        '$ A = B C = & D $'
    ),
    ['move_across_three_op_classes'] = move_wrapper(
        '$ A = B and C arrow.r.double & D = E\\C $',
        { 'TypstarAlignMoveLeft', 'TypstarAlignMoveLeft' },
        '$ A = & B and C arrow.r.double D = E $'
    ),
    ['move_prev_left_from_next_line'] = move_wrapper(
        '$\\\n  A = B <==> & C = D \\\n  ==> & E\\C\\\n$',
        { 'TypstarAlignMovePrevLeft' },
        '$\\\n  A = & B <==> C = D \\\n  ==> & E\\\n$'
    ),
    ['move_prev_right_from_next_line'] = move_wrapper(
        '$\\\n  & A = B <==> C = D \\\n  ==> & E\\C\\\n$',
        { 'TypstarAlignMovePrevRight', 'TypstarAlignMovePrevRight' },
        '$\\\n  A = B <==> & C = D \\\n  ==> & E\\\n$'
    ),
    ['move_prev_noop_when_no_previous_segment'] = move_wrapper(
        '$ A = & B\\C $',
        { 'TypstarAlignMovePrevLeft' },
        '$ A = & B $'
    ),
    ['move_rightmost_left_to_left_chunk_and_clamp'] = move_wrapper('$ <==> && x^2 - 5x + & 6 = 0\\C $', {
        'TypstarAlignMoveLeft',
        'TypstarAlignMoveLeft',
        'TypstarAlignMoveLeft',
    }, '$ <==> && & x^2 - 5x + 6 = 0 $'),
    ['move_rightmost_right_from_left_chunk'] = move_wrapper('$ <==> && & x^2 - 5x + 6 = 0\\C $', {
        'TypstarAlignMoveRight',
        'TypstarAlignMoveRight',
        'TypstarAlignMoveRight',
        'TypstarAlignMoveRight',
    }, '$ <==> && x^2 - 5x + 6 = & 0 $'),
    ['move_rightmost_between_slots_left'] = move_wrapper(
        '$ <==> && x^2 - 5x + 6 & = 0\\C $',
        { 'TypstarAlignMoveLeft' },
        '$ <==> && x^2 - 5x + & 6 = 0 $'
    ),
    ['move_rightmost_between_slots_right'] = move_wrapper(
        '$ <==> && x^2 - 5x + 6 & = 0\\C $',
        { 'TypstarAlignMoveRight' },
        '$ <==> && x^2 - 5x + 6 = & 0 $'
    ),
    ['move_rightmost_ignores_ops_before_left_chunk'] = move_wrapper(
        '$ A = B && x = & C\\C $',
        { 'TypstarAlignMoveLeft', 'TypstarAlignMoveLeft' },
        '$ A = B && & x = C $'
    ),
    ['move_prev_rightmost_with_two_chunks'] = move_wrapper(
        '$\\\n       && x^2 - 5x + 6 & = 0 \\\n  <==> &&            x & = 5/2\\C\\\n$',
        { 'TypstarAlignMovePrevLeft' },
        '$\\\n       && x^2 - 5x + & 6 = 0 \\\n  <==> &&            x & = 5/2\\\n$'
    ),
    ['move_single_double_ampersand_chunk'] = move_wrapper(
        '$ A = && B + C\\C $',
        { 'TypstarAlignMoveRight' },
        '$ A = B + && C $'
    ),
    ['move_single_double_ampersand_chunk_to_prepend'] = move_wrapper(
        '$ A = && B + C\\C $',
        { 'TypstarAlignMoveLeft', 'TypstarAlignMoveLeft' },
        '$ && A = B + C $'
    ),
    ['move_rightmost_with_three_chunks_clamps_at_middle_chunk'] = move_wrapper(
        '$ &&& a && b = & c\\C $',
        { 'TypstarAlignMoveLeft', 'TypstarAlignMoveLeft' },
        '$ &&& a && & b = c $'
    ),
})

helper:add_cases('auto_align_three_classes', {
    ['implies_ignores_and_falls_back_to_prepend'] = ali_wrapper(
        '$ A = B and C = D\\C $',
        '$ & A = B and C = D \\\n==> &  $',
        '==>'
    ),
    ['implies_matches_implies_over_and'] = ali_wrapper(
        '$ A = B and C <==> D = E\\C $',
        '$ A = B and C <==> & D = E \\\n==> &  $',
        '==>'
    ),
    ['implies_matches_arrow_r_double'] = ali_wrapper(
        '$ A = B and C arrow.r.double D = E\\C $',
        '$ A = B and C arrow.r.double & D = E \\\n==> &  $',
        '==>'
    ),
    ['or_matches_and_over_eq_and_implies'] = ali_wrapper(
        '$ A <==> B = C and D = E\\C $',
        '$ A <==> B = C and & D = E \\\nor  &  $',
        'or'
    ),
    ['or_matches_xor'] = ali_wrapper('$ A = B xor C = D\\C $', '$ A = B xor & C = D \\\nor  &  $', 'or'),
    ['eq_matches_last_eq_in_three_class_line'] = ali_wrapper(
        '$ A <==> B and C = D = E\\C $',
        '$ A <==> B and C = D = & E \\\n= &  $'
    ),
    ['or_does_not_match_inside_norm_or_order'] = ali_wrapper(
        '$ Norm x = order y\\C $',
        '$ & Norm x = order y \\\nor  &  $',
        'or'
    ),
    ['plus_matches_first_plus_or_minus'] = ali_wrapper('$ x = a + b - c\\C $', '$ x = a + & b - c \\\n+ &  $', '+'),
    ['plus_matches_plus_minus_dotted_variant'] = ali_wrapper(
        '$ x = a plus.minus b + c\\C $',
        '$ x = a plus.minus & b + c \\\n+ &  $',
        '+'
    ),
    ['dot_matches_dot_c_but_ignores_union_dot'] = ali_wrapper(
        '$ A union.dot B dot.c C\\C $',
        '$ A union.dot B dot.c & C \\\n+ &  $',
        '+'
    ),
    ['move_across_plus_minus_and_eq'] = move_wrapper(
        '$ x = a plus.minus & b + c\\C $',
        { 'TypstarAlignMoveLeft' },
        '$ x = & a plus.minus b + c $'
    ),
})

local function ali_multi_wrapper(initial, slots, expected)
    return function()
        helper:set_buffer(initial)
        helper.child.bo.filetype = 'typst'
        helper.child.cmd('startinsert')
        helper.child.cmd('lua vim.treesitter.get_parser():parse()')

        local input = ' ali'
        for idx = 1, #input do
            pcall(helper.child.type_keys, 3, string.char(input:byte(idx)))
        end

        for slot_idx, text in ipairs(slots) do
            if slot_idx > 1 then helper:jump() end
            for idx = 1, #text do
                pcall(helper.child.type_keys, 3, string.char(text:byte(idx)))
            end
        end

        helper.child.cmd('lua vim.wait(20, function() return false end)')
        local buf = table.concat(helper.child.api.nvim_buf_get_lines(0, 0, -1, true), '\n')
        helper.eq(buf, expected)
    end
end

helper:add_cases('auto_align_multi_ampersand', {
    ['double_and_single_chunks'] = ali_multi_wrapper(
        '$\\\n  && x^2 - 5x + 6 & = 0\\C\\\n$',
        { '<==>', 'x', '= 5/2' },
        '$\\\n  && x^2 - 5x + 6 & = 0 \\\n  <==> && x & = 5/2\\\n$'
    ),
    ['chain_from_second_line'] = ali_multi_wrapper(
        '$\\\n  && x^2 - 5x + 6 & = 0 \\\n  <==> && x & = 5/2\\C\\\n$',
        { '<==>', 'x', 'in {2, 3}.' },
        '$\\\n  && x^2 - 5x + 6 & = 0 \\\n  <==> && x & = 5/2 \\\n  <==> && x & in {2, 3}.\\\n$'
    ),
    ['single_double_ampersand_chunk'] = ali_multi_wrapper(
        '$ && x = a\\C $',
        { '<==>', 'y = b' },
        '$ && x = a \\\n<==> && y = b $'
    ),
    ['triple_double_single_chunks'] = ali_multi_wrapper(
        '$ &&& a && b & c\\C $',
        { '==>', 'd', 'e', 'f' },
        '$ &&& a && b & c \\\n==> &&& d && e & f $'
    ),
    ['trailing_call_closing_paren'] = ali_multi_wrapper(
        '  $\\\n       && x^2 -5x + 6 & = 0 \\\n  <==> &&           x & = 5/2 plus.minus sqrt(25/4 - 6)\\C\\\n$',
        { '<==>', 'x', '= 5/2 plus.minus 1/2' },
        '  $\\\n       && x^2 -5x + 6 & = 0 \\\n  <==> &&           x & = 5/2 plus.minus sqrt(25/4 - 6) \\\n  <==> && x & = 5/2 plus.minus 1/2\\\n$'
    ),
    ['trailing_subscript_group_closing_paren'] = ali_multi_wrapper(
        '$\\\n  && a & = b + sum_(k = 0)\\C\\\n$',
        { '<==>', 'a', '= c' },
        '$\\\n  && a & = b + sum_(k = 0) \\\n  <==> && a & = c\\\n$'
    ),
})

return helper.test_set
