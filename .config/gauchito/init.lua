-- gau [files...]
--
-- My own editor: Vim's grammar of motions, objects and operators over Helix's selections, grown
-- from helix.lua.

-- Pieces of a screen. Each draws into the frame or region it is given, from its corner, and knows
-- nothing about modes, documents or keys; what they show and where is the config's.
local ui = {}
do
    local width = gauchito.width

    -- `text` and spaces after it, `w` cells in all.
    function ui.pad(text, w) return text .. string.rep(' ', math.max(w - width(text), 0)) end

    -- Row `y` across `f` in `style`, with `left` from its left edge and `right` against the right
    -- one. Where they meet, `left` shows.
    function ui.bar(f, y, left, right, style)
        f:region(0, y, f.w, 1):clear()
        f:text(0, y, string.rep(' ', f.w), style)
        if right then f:text(math.max(f.w - width(right), 0), y, right, style) end
        f:text(0, y, left, style)
    end

    -- A rounded line border around `f` with `title` on its top edge. Answers the region inside it.
    function ui.box(f, title)
        title = title or ''
        local inner = math.max(f.w - 2, 0)
        f:clear()
        f:text(0, 0, '╭' .. title .. string.rep('─', inner - width(title)) .. '╮')
        for y = 1, f.h - 2 do
            f:text(0, y, '│' .. string.rep(' ', inner) .. '│')
        end
        if f.h > 1 then f:text(0, f.h - 1, '╰' .. string.rep('─', inner) .. '╯') end
        return f:region(1, 1, inner, math.max(f.h - 2, 0))
    end

    -- `count` items one per row from `offset`, scrolled so `cursor` shows. `row(r, i, chosen)`
    -- draws item `i` into its one-row region `r`. Answers the offset, for the next draw to keep.
    function ui.list(f, count, cursor, offset, row)
        offset = math.max(math.min(offset or 0, cursor - 1), cursor - f.h, 0)
        for y = 0, f.h - 1 do
            local i = offset + y + 1
            if i > count then break end
            row(f:region(0, y, f.w, 1), i, i == cursor)
        end
        return offset
    end

    -- A `w` by `h` region of `f` next to cell `x`, `y`: under it when it fits, over it otherwise,
    -- and moved left as far as it takes to stay inside.
    function ui.popup(f, x, y, w, h)
        w, h = math.min(w, f.w), math.min(h, f.h)
        local top = y + 1 + h <= f.h and y + 1 or math.max(y - h, 0)
        return f:region(math.max(math.min(x, f.w - w), 0), top, w, h)
    end

    -- The rows of `view` from its top, into `f` past a gutter `opts.gutter` cells wide. Answers the
    -- cell where byte `opts.at` landed, when it shows.
    --
    -- `opts.spans(n)` styles line `n`, `opts.number(g, n, k)` draws row `k` of line `n` into its
    -- gutter region `g`, and `opts.decorate(text, n, k, row, y)` draws over the text region after
    -- each row.
    function ui.pane(f, view, opts)
        local buf, gw = view.buf, opts.gutter or 0
        local text = f:region(gw, 0, math.max(f.w - gw, 0), f.h)
        local line = opts.at and buf:line_at(opts.at)
        local n, k = view:top()
        local cx, cy
        for y = 0, f.h - 1 do
            if n >= buf:line_count() then break end
            local rows = view:rows(n)
            local row = rows[k]
            if opts.number then opts.number(f:region(0, y, gw, 1), n, k) end
            local w = math.max(k == #rows and text.w - row.x or row.to - row.from, 0)
            local spans = opts.spans and opts.spans(n)
            local cells = text:region(row.x, y, w, 1)
            local x = cells:line(0, 0, buf, n, row.from, view.tab_width, spans, n == line and opts.at or nil)
            if x then
                cx, cy = gw + row.x + x, y
            end
            if opts.decorate then opts.decorate(text, n, k, row, y) end
            k = k + 1
            if k > #rows then
                n, k = n + 1, 1
            end
        end
        return cx, cy
    end
end

-- Keys to commands. A menu is a list of { keys, target } entries, where keys are the names of the
-- keys that reach it, separated by spaces, and the target is a command, which the keymap never
-- looks into, or another menu. A reader is fed one key at a time and says when a command is ready.
local keymap = {}
do
    local BASES = { space = 'space', enter = 'ret' }

    -- Helix's notation, which its keymaps and vim's read alike: modifiers in the order S-, A-, C-,
    -- and a char carries its own shift, so shift-a is `A` and shift-tab is `S-tab`.
    function keymap.name(key)
        local base = key.code == 'char' and (key.ch == '-' and 'minus' or key.ch)
            or BASES[key.code]
            or key.code:gsub('^f(%d)', 'F%1')
        return (key.shift and key.code ~= 'char' and 'S-' or '')
            .. (key.alt and 'A-' or '')
            .. (key.ctrl and 'C-' or '')
            .. base
    end

    local function is_menu(target) return type(target) == 'table' and target.map ~= nil end

    function keymap.menu(title, entries)
        local node = { title = title, entries = entries, map = {} }
        for _, entry in ipairs(entries) do
            for name in entry[1]:gmatch('%S+') do
                node.map[name] = entry
            end
        end
        return node
    end

    -- What an infobox lists for a menu: `label(names)` spells the keys of an entry, and
    -- `describe(command)` what a command does. A menu is described by its title.
    function keymap.info(node, describe, label)
        label = label or function(names) return table.concat(names, ', ') end
        local items = {}
        for _, entry in ipairs(node.entries) do
            local names = {}
            for name in entry[1]:gmatch('%S+') do
                table.insert(names, name)
            end
            local text = is_menu(entry[2]) and entry[2].title or describe(entry[2])
            table.insert(items, { label(names), text })
        end
        return { title = node.title, items = items }
    end

    -- A reader walks menus as keys arrive. Digits before the first key say how many times, as in
    -- Helix and Vim.
    --
    -- `feed(root, key)` answers nil while it waits for more keys, false for a key nothing is bound
    -- to, and otherwise { command, count, has_count }. While it waits, `node` is the menu it is in.
    local Reader = {}
    Reader.__index = Reader

    function keymap.reader() return setmetatable({}, Reader) end

    function Reader:reset()
        self.node, self.count, self.counting = nil, nil, nil
    end

    function Reader:feed(root, key)
        local name = keymap.name(key)
        if not self.node then
            self.node, self.counting = root, true
        end
        if self.counting and name:match(self.count and '^%d$' or '^[1-9]$') then
            self.count = (self.count or 0) * 10 + tonumber(name)
            return nil
        end
        self.counting = false
        local entry = self.node.map[name]
        if not entry then
            self:reset()
            return false
        end
        if is_menu(entry[2]) then
            self.node = entry[2]
            return nil
        end
        local hit = { command = entry[2], count = self.count or 1, has_count = self.count ~= nil }
        self:reset()
        return hit
    end
end

-- One line of text and a cursor in it, edited with insert mode's keys: `C-w` deletes the word
-- before the cursor, `C-b` and `C-f` move a char, `backspace` deletes one.
local Line = {}
do
    Line.__index = Line

    function Line.new(text)
        text = text or ''
        return setmetatable({ text = text, pos = #text }, Line)
    end

    local function back(text, pos) return utf8.offset(text, -1, pos + 1) - 1 end

    local function forward(text, pos) return utf8.offset(text, 2, pos + 1) - 1 end

    function Line:set(text, pos)
        self.text, self.pos = text, pos
    end

    function Line:insert(text)
        self:set(self.text:sub(1, self.pos) .. text .. self.text:sub(self.pos + 1), self.pos + #text)
    end

    function Line:feed(key)
        local name = keymap.name(key)
        local text, pos = self.text, self.pos

        if name == 'backspace' and pos > 0 then
            local start = back(text, pos)
            self:set(text:sub(1, start) .. text:sub(pos + 1), start)
        elseif name == 'C-w' then
            local start = text:sub(1, pos):find('[^%s]*%s*$') - 1
            self:set(text:sub(1, start) .. text:sub(pos + 1), start)
        elseif name == 'C-b' and pos > 0 then
            self.pos = back(text, pos)
        elseif name == 'C-f' and pos < #text then
            self.pos = forward(text, pos)
        elseif key.ch and not key.ctrl and not key.alt then
            self:insert(key.ch)
        end
    end

    -- The cells from the start of the line to the cursor.
    function Line:x() return gauchito.width(self.text:sub(1, self.pos)) end
end

-- A line of text after a `label`, edited as a `Line`. It is fed one key at a time and says when
-- the line is accepted or cancelled. `change(text)` runs on every edit.
local Prompt = {}
do
    Prompt.__index = Prompt

    function Prompt.new(opts)
        return setmetatable(
            { label = opts.label or '', line = Line.new(opts.text), change = opts.change, at = opts.at },
            Prompt
        )
    end

    function Prompt:feed(key)
        local name = keymap.name(key)

        if name == 'C-c' then return 'cancel' end
        if name == 'ret' then return 'accept' end

        local before = self.line.text
        self.line:feed(key)
        if self.change and self.line.text ~= before then self.change(self.line.text) end
    end

    function Prompt:paste(text)
        self.line:insert(text)
        if self.change then self.change(self.line.text) end
    end

    -- Into row 0 of `f`, across it, in `style`. Answers the cell of the cursor.
    function Prompt:draw(f, style)
        ui.bar(f, 0, self.label .. self.line.text, nil, style)
        return gauchito.width(self.label) + self.line:x(), 0
    end
end

-- A list filtered by a query typed as a `Line`, one key at a time. Items are tables with a `label`,
-- ranked by the host's fuzzy matcher, with `paths` for file paths; `search`, when given, replaces
-- the items on every change of the query instead of filtering them. Fed a key, it answers 'accept'
-- with the item under the cursor, 'cancel', or nil. `matches` are the items shown, best first, each
-- match's `positions` the bytes of its label that matched; `total` is how many match.
--
-- `columns`, when given, are { name, text } with `text(item)` the item's cell, ranked by column
-- `primary`, the way Helix's picker columns are: with more than one a header names them, and each
-- is as wide as its name or the widest cell drawn so far, one cell apart.
local Picker = {}
do
    -- More than a screen can show, few enough to rank fast.
    local LIMIT = 10000

    Picker.__index = Picker

    function Picker.new(opts)
        local p = setmetatable(
            {
                query = Line.new(),
                items = opts.items or {},
                matches = {},
                positions = {},
                total = 0,
                listed = opts.items ~= nil,
                search = opts.search,
                live = opts.live,
                stream = opts.stream,
                each = opts.each,
                columns = opts.columns,
            },
            Picker
        )
        if p.columns then
            local primary = p.columns[opts.primary or 1]
            for _, item in ipairs(p.items) do
                item.label = primary.text(item)
            end
            p.widths = {}
            for i, column in ipairs(p.columns) do
                p.widths[i] = gauchito.width(column.name)
            end
        end
        if not p.search and not p.live then p.matcher = Picker.matcher(p.items, opts.paths) end
        p:filter()
        if p.stream and not p.live then p:fill(function(found) p.stream(found) end) end
        return p
    end

    -- Fills the picker in the background: `stream` sends lists into a channel as it finds them, and
    -- `each` turns a list into items, which reach the main loop as events. An event names the
    -- coroutine that read it, so what a search that was replaced had posted is dropped.
    function Picker:fill(stream)
        local found = gauchito.channel()
        local reading
        self.finding = coroutine.create(function()
            stream(found)
            coroutine.yield({ 'close', found })
        end)
        reading = coroutine.create(function()
            while true do
                local list = coroutine.yield({ 'recv', found })
                if not list then return end
                coroutine.yield({ 'post', { kind = 'filled', reading = reading, items = self.each(list) } })
            end
        end)
        self.reading = reading
        coroutine.yield(self.finding)
        coroutine.yield(self.reading)
    end

    -- More items for the list. The cursor stays on its row while they come in. A live picker shows
    -- them as they are: its query was the search.
    function Picker:add(items)
        local labels = {}
        for i, item in ipairs(items) do
            table.insert(self.items, item)
            labels[i] = item.label
        end
        if self.live then
            self.matches, self.total = self.items, #self.items
            return
        end
        self.matcher:add(labels)
        local cursor = self.cursor
        self:filter()
        self.cursor = math.max(1, math.min(cursor, #self.matches))
    end

    function Picker.matcher(items, paths)
        local labels = {}
        for i, item in ipairs(items) do
            labels[i] = item.label
        end
        return gauchito.matcher(labels, { paths = paths })
    end

    function Picker:filter()
        self.cursor = 1
        if self.live then
            -- The query is the search: the last one stops and the list starts over.
            self:stop()
            self.items, self.matches, self.positions, self.total = {}, {}, {}, 0
            local query = self.query.text
            if query ~= '' then self:fill(function(found) self.stream(found, query) end) end
            return
        end
        if self.search then
            -- In the background, so typing never waits on it, and a new query cancels the last one.
            self:stop()
            local query = self.query.text
            local job
            job = coroutine.create(function()
                coroutine.yield({ 'post', { kind = 'found', job = job, found = self.search(query) } })
            end)
            self.job = job
            coroutine.yield(job)
            return
        end
        local hits, total = coroutine.yield({ 'match', self.matcher, self.query.text, LIMIT })
        self.matches, self.positions, self.total = {}, {}, total
        for i, hit in ipairs(hits) do
            self.matches[i] = self.items[hit.index]
            self.positions[i] = hit.positions
        end
    end

    -- What the search in the background found. A search over a list that was given keeps the list:
    -- it is what the picker counts and a popup sizes itself by.
    function Picker:found(found)
        self.job = nil
        if not self.listed then self.items = found end
        self.matches, self.positions, self.total = found, {}, #found
    end

    function Picker:stop()
        for _, name in ipairs({ 'job', 'finding', 'reading' }) do
            if self[name] then coroutine.yield({ 'cancel', self[name] }) end
            self[name] = nil
        end
    end

    function Picker:move(to)
        if #self.matches > 0 then self.cursor = (to - 1) % #self.matches + 1 end
    end

    function Picker:paste(text)
        self.query:insert(text)
        self:filter()
    end

    function Picker:feed(key)
        local name = keymap.name(key)
        if name == 'C-c' then
            return 'cancel'
        elseif name == 'ret' or name == 'C-y' then
            return 'accept', self.matches[self.cursor]
        elseif name == 'up' or name == 'C-p' then
            self:move(self.cursor - 1)
        elseif name == 'down' or name == 'C-n' then
            self:move(self.cursor + 1)
        else
            local before = self.query.text
            self.query:feed(key)
            if self.query.text ~= before then self:filter() end
        end
    end

    -- One row of cells, each padded to its column.
    function Picker:row(cell)
        local cells = {}
        for i, column in ipairs(self.columns) do
            cells[i] = ui.pad(cell(column), self.widths[i])
        end
        return table.concat(cells, ' ')
    end

    -- Into `f`: the query and how many match over a rule, the header if any, and the matches under
    -- it, the one under the cursor in `style`. Answers the cell of the cursor in the query.
    function Picker:draw(f, style)
        local counter = self.total .. '/' .. #self.items
        f:text(1, 0, self.query.text)
        f:text(math.max(f.w - 1 - gauchito.width(counter), 0), 0, counter)
        f:text(0, 1, string.rep('─', f.w))
        local top = self.columns and #self.columns > 1 and 3 or 2
        local rows = f:region(0, top, f.w, math.max(f.h - top, 0))
        local function text(item)
            return self.columns and self:row(function(c) return c.text(item) end) or item.label
        end
        if self.columns then
            -- The rows on screen widen the columns first, so every row of this frame lines up.
            ui.list(rows, #self.matches, self.cursor, self.offset, function(_, i)
                for k, column in ipairs(self.columns) do
                    self.widths[k] = math.max(self.widths[k], gauchito.width(column.text(self.matches[i])))
                end
            end)
            if top == 3 then f:text(0, 2, '   ' .. self:row(function(c) return c.name end)) end
        end
        self.offset = ui.list(
            rows,
            #self.matches,
            self.cursor,
            self.offset,
            function(r, i, chosen)
                r:text(
                    0,
                    0,
                    ui.pad(' ' .. (chosen and '> ' or '  ') .. text(self.matches[i]), r.w),
                    chosen and style or nil
                )
            end
        )
        return 1 + self.query:x(), 0
    end
end

-- An undo tree over one buffer and one selection, as Helix keeps one (helix-core/src/history.rs).
-- Edits go through `edit` and pile up in an open step until `commit`, which makes the step a node:
-- the versions of its batches, its parent, and when it was made. A node's `last` child is where redo
-- goes. Undoing a node undoes its batches and keeps the version of that undo, so redoing it is
-- the undo of the undo. A node restores the selection its step started from on
-- undo, and the one it ended with on redo; going back to a node gives back its exact text, so plain
-- numbers hold.
--
-- `nodes[1]` is the root, the text the buffer started with, and `at` the node the text is at.
--
-- Each node keeps a mark over the change Helix would call its last edit (History::last_edit_pos):
-- the one that touches the primary range the step started from, or the first. It grows at both
-- edges, so typing at its end stays inside, as Helix composes a step into one change.
local History = {}
do
    History.__index = History

    function History.new(buf, sel)
        return setmetatable({ buf = buf, sel = sel, nodes = { {} }, at = 1, saved = 1, ns = gauchito.namespace() }, History)
    end

    -- Remembers this point as the one on disk. Going back to it isn't a change.
    function History:mark_saved()
        self:commit()
        self.saved = self.at
    end

    function History:modified() return self.open ~= nil or self.at ~= self.saved end

    -- `changed(edits)`, when set, hears every change, an undo's too.
    function History:changed_by(edits)
        if self.changed then self.changed(edits) end
    end

    -- The version of the batch that undoes `versions`, in a list that is empty when nothing changes.
    local function revert(history, versions)
        if #versions == 0 then return {} end
        local v, edits = history.buf:undo(versions)
        history:changed_by(edits)
        return { v }
    end

    -- The host leaves a cursor before text typed at it. Every end of `by` that a change with text
    -- landed on goes after that text, and the others go where the host moved them.
    local function carry(buf, by, before, primary, v0, changes, order, spans)
        local function moved(pos)
            local lo, hi = 1, #order
            while lo <= hi do
                local mid = (lo + hi) // 2
                if changes[order[mid]][1] <= pos then
                    lo = mid + 1
                else
                    hi = mid - 1
                end
            end
            for j = hi, 1, -1 do
                local i = order[j]
                if changes[i][2] < pos then break end
                if #changes[i][3] > 0 then return spans[i][2] end
            end
            return buf:map(pos, v0, 'left')
        end
        for i, r in ipairs(before) do
            before[i] = { anchor = moved(r.anchor), head = moved(r.head) }
        end
        by:set(before, primary)
    end

    -- `changes` are { from, to, text } over the text before any of them, in any order, by `by` (a
    -- selection, or nobody). Answers where each text went in, in the order given.
    function History:edit(changes, by)
        if #changes == 0 then return {} end
        local order = {}
        for i = 1, #changes do
            order[i] = i
        end
        table.sort(order, function(a, b) return changes[a][1] < changes[b][1] end)
        local spans, delta = {}, 0
        for _, i in ipairs(order) do
            local c = changes[i]
            local p = c[1] + delta
            spans[i] = { p, p + #c[3] }
            delta = delta + #c[3] - (c[2] - c[1])
        end
        local first = not self.open
        if first then self.open = { before = self.sel.ranges, primary = self.sel.primary, versions = {} } end
        local splices = {}
        for i, c in ipairs(changes) do
            splices[i] = gauchito.splice(c[1], c[2], c[3])
        end
        local before, primary, v0 = by and by.ranges, by and by.primary, self.buf.version
        local v, edits = self.buf:apply(splices)
        table.insert(self.open.versions, v)
        if by then carry(self.buf, by, before, primary, v0, changes, order, spans) end
        self:changed_by(edits)
        if first then
            local r = self.open.before[self.open.primary]
            local lo, hi = math.min(r.anchor, r.head), math.max(r.anchor, r.head)
            local chosen = order[1]
            for i, c in ipairs(changes) do
                -- Range::overlaps: both start at one place, or each starts before the other ends.
                if c[1] == lo or (c[2] > lo and hi > c[1]) then
                    chosen = i
                    break
                end
            end
            local span = spans[chosen]
            self.open.at =
                self.buf:mark(self.ns, { { from = span[1], to = span[2], gravity = { 'left', 'right' } } })[1]
        end
        return spans
    end

    -- Where the last edit of the node you stand on ended, or nil at the root.
    function History:last_edit()
        local node = self.nodes[self.at]
        if not node.at then return nil end
        return self.buf:marks(self.ns, { node.at })[1].to
    end

    -- The whole text becomes `text` as one more batch of the open step: only what differs changes,
    -- so cursors and marks on the rest stay.
    function History:replace(text)
        local before, primary = self.sel.ranges, self.sel.primary
        local v, edits = self.buf:replace(text)
        if not v then return end
        if not self.open then self.open = { before = before, primary = primary, versions = {} } end
        table.insert(self.open.versions, v)
        self:changed_by(edits)
    end

    function History:commit()
        local node = self.open
        if not node then return end
        self.open = nil
        node.after, node.after_primary = self.sel.ranges, self.sel.primary
        node.parent = self.at
        table.insert(self.nodes, node)
        self.nodes[self.at].last = #self.nodes
        self.at = #self.nodes
    end

    -- Both answer the ranges and primary to restore, or nil at the end of the history.
    function History:undo()
        self:commit()
        if self.at == 1 then return nil end
        local node = self.nodes[self.at]
        node.undone = revert(self, node.versions)
        self.at = node.parent
        return node.before, node.primary
    end

    function History:redo()
        self:commit()
        local i = self.nodes[self.at].last
        if not i then return nil end
        local node = self.nodes[i]
        node.versions = revert(self, node.undone)
        self.at = i
        return node.after, node.after_primary
    end
end

-- Helix's languages.toml, as gau carries it, with ~/.config/helix/languages.toml on top the way
-- Helix merges them, so both editors agree. `load` reads them once, before any file opens.
local languages = {}
do
    local ARRAY = getmetatable(gauchito.json.array({}))

    -- helix-loader's merge_toml_values: lists of named tables merge by name, tables by key, each
    -- `depth` levels down; past that, and for anything else, the right one wins.
    local function merge(left, right, depth)
        local both = type(left) == 'table' and type(right) == 'table'
        local arrays = both and getmetatable(left) == ARRAY and getmetatable(right) == ARRAY
        if not both or depth == 0 or (getmetatable(left) == ARRAY) ~= (getmetatable(right) == ARRAY) then return right end

        if arrays then
            for _, item in ipairs(right) do
                local at
                for i, other in ipairs(left) do
                    if item.name and other.name == item.name then at = i end
                end
                if at then
                    table.insert(left, merge(table.remove(left, at), item, depth - 1))
                else
                    table.insert(left, item)
                end
            end
            return left
        end

        for key, value in pairs(right) do
            left[key] = merge(left[key], value, depth - 1)
        end
        return left
    end

    -- Answers what is wrong with the user's languages.toml, if anything; the host's table stands
    -- alone then.
    function languages.load()
        local all = gauchito.languages()
        local problem
        local bytes = coroutine.yield({ 'read', gauchito.dirs.home .. '/.config/helix/languages.toml' })
        if bytes then
            local mine, err = gauchito.toml.decode(bytes)
            if mine then
                all = merge(all, mine, 3)
            else
                problem = 'languages.toml: ' .. err
            end
        end

        languages.list = all.language
        languages.servers = all['language-server']
        languages.by_type, languages.globs = {}, {}
        for _, language in ipairs(languages.list) do
            for _, kind in ipairs(language['file-types'] or {}) do
                if type(kind) == 'table' then
                    table.insert(languages.globs, { glob = kind.glob, language = language })
                elseif not languages.by_type[kind] then
                    languages.by_type[kind] = language
                end
            end
        end
        return problem
    end

    -- Helix's order: a glob, then the extension or the whole name, then the shebang of `first`.
    function languages.of(path, first)
        if not languages.list then return nil end

        if path then
            for _, entry in ipairs(languages.globs) do
                if gauchito.glob(entry.glob, path) then return entry.language end
            end

            local name = path:match('[^/]+$')
            local found = languages.by_type[name:match('%.([^.]+)$') or ''] or languages.by_type[name]
            if found then return found end
        end

        local program = first and (first:match('^#!%s*%S*/env%s+(%S+)') or first:match('^#!%s*%S*/(%S+)'))
        program = program and program:match('^[^%s%.%d]+')
        if not program then return nil end
        for _, language in ipairs(languages.list) do
            for _, shebang in ipairs(language.shebangs or {}) do
                if program == shebang then return language end
            end
        end
    end

    -- The first server a language names, with its spec: a name, or { name = ... }.
    -- The pairs typed as one where a language names none, Helix's default.
    languages.auto_pairs = { ['('] = ')', ['['] = ']', ['{'] = '}', ["'"] = "'", ['"'] = '"', ['`'] = '`' }

    -- A language's `auto-pairs`: its own table, none at all when it is false, or the default.
    function languages.pairs(language)
        local own = language and language['auto-pairs']
        if own == false then return {} end
        if type(own) == 'table' then return own end
        return languages.auto_pairs
    end

    -- `gau --health [language]`, as `hx --health`: each language with its servers and its formatter,
    -- and whether the program of each is installed. With a language, also where each one is.
    function languages.health(only)
        local chosen = {}
        for _, language in ipairs(languages.list) do
            if not only or language.name == only then table.insert(chosen, language) end
        end
        if #chosen == 0 then return { "Language '" .. only .. "' not found" } end
        table.sort(chosen, function(a, b) return a.name < b.name end)

        local programs, asked = {}, {}
        local function ask(program)
            if program and not asked[program] then
                asked[program] = true
                table.insert(programs, program)
            end
        end
        local function server_of(entry) return type(entry) == 'table' and entry.name or entry end
        for _, language in ipairs(chosen) do
            for _, entry in ipairs(language['language-servers'] or {}) do
                local spec = languages.servers[server_of(entry)]
                ask(spec and spec.command)
            end
            ask(language.formatter and language.formatter.command)
        end

        -- One shell answers where every program is, a line each, empty for the ones it can't find.
        local run = { 'run', 'sh', '-c', 'for c in "$@"; do command -v "$c" || echo; done', 'sh' }
        table.move(programs, 1, #programs, #run + 1, run)
        local out = coroutine.yield(run)
        local found, i = {}, 0
        for line in (out and out.stdout or ''):gmatch('([^\n]*)\n') do
            i = i + 1
            if line ~= '' then found[programs[i]] = line end
        end

        local function mark(program) return found[program] and '✓ ' or '✘ ' end

        local rows, detail = { { 'Language', 'Language servers', 'Formatter' } }, {}
        for _, language in ipairs(chosen) do
            local servers = {}
            for _, entry in ipairs(language['language-servers'] or {}) do
                local name = server_of(entry)
                local program = languages.servers[name] and languages.servers[name].command
                table.insert(servers, mark(program) .. name)
                table.insert(detail, '  ' .. mark(program) .. name .. ': ' .. (found[program] or "'" .. tostring(program) .. "' not found in $PATH"))
            end

            local formatter = 'None'
            if language.formatter then
                local program = language.formatter.command
                formatter = mark(program) .. program
                table.insert(detail, '  ' .. mark(program) .. program .. ': ' .. (found[program] or "'" .. program .. "' not found in $PATH"))
            end

            table.insert(rows, { language.name, servers[1] or 'None', formatter })
            for k = 2, #servers do
                table.insert(rows, { '', servers[k], '' })
            end
        end

        local widths = { 0, 0, 0 }
        for _, row in ipairs(rows) do
            for k, cell in ipairs(row) do
                widths[k] = math.max(widths[k], gauchito.width(cell))
            end
        end

        local lines = {}
        for _, row in ipairs(rows) do
            local cells = {}
            for k, cell in ipairs(row) do
                cells[k] = cell .. string.rep(' ', widths[k] - gauchito.width(cell))
            end
            table.insert(lines, (table.concat(cells, '  '):gsub(' +$', '')))
        end
        if only then table.move(detail, 1, #detail, #lines + 1, lines) end
        return lines
    end

    function languages.server_of(language)
        local first = (language['language-servers'] or {})[1]
        if type(first) == 'table' then first = first.name end
        if not first then return nil end
        return first, languages.servers[first]
    end
end

-- What part of a buffer is on screen, with soft wrap. A line breaks into rows, a row is
-- { from, to, x }: the columns of the line it shows and the cell where it starts. The first row on
-- screen is (n, k), the line and its row from 1; the line is a mark at its start, so the view stays
-- on its text when lines come or go above it, and text typed right there stays below, like Helix's
-- Assoc::Before.
--
-- `size` is a { width, height } table the config keeps up to date; views of one window share it.
-- `wrap(buf, n, width, tab_width, soft)` breaks a line into rows. `soft` is Helix's soft-wrap table:
-- `enable`, `max-wrap`, `max-indent-retain`, `wrap-indicator` and `wrap-at-text-width`, which wraps
-- at `text_width` when the view is wider. With `enable = false` a line is one row and the view
-- scrolls sideways to keep the cursor in it.
local View = {}
do
    View.__index = View

    -- Helix's char_is_word, which `wrap` breaks around: letters, digits and `_`.
    local WORD = '_'

    -- Helix's soft wrap, ported from helix-core/src/doc_formatter.rs. A word runs up to and
    -- including the first grapheme that isn't a word char. A word that would cross the edge moves
    -- to the next row, under the line's indent and a 2 cell wrap indicator, unless it is wider than
    -- max-wrap; then it breaks where it hits the edge. The line break takes a cell too, so a line
    -- that fills the row exactly puts it on a row of its own.
    function View.wrap(buf, n, w, tw, soft)
        soft = soft or {}
        local bol, eol = buf:bol(n), buf:eol(n)
        local total = buf:col_of(eol, tw)
        if total < w or w <= 10 then return { { from = 0, to = total, x = 0 } } end
        local max_wrap = math.min(soft['max-wrap'] or 20, w // 4)
        local max_indent = math.min(soft['max-indent-retain'] or 40, w * 2 // 5)
        local mark = gauchito.width(soft['wrap-indicator'] or '↪ ')
        local list = { { from = 0, x = 0 } }
        local vis, indent = 0, nil
        local pos = bol
        local function new_row(at)
            local carry = indent and indent <= max_indent and indent or 0
            list[#list].to = at
            table.insert(list, { from = at, x = carry + mark })
            vis = carry + mark
        end
        while pos < eol do
            local start, ww = pos, 0
            while true do
                if vis + ww >= w then
                    if ww > max_wrap then break end
                    new_row(buf:col_of(start, tw))
                end
                if pos >= eol then break end
                local nxt = buf:right_inline(pos)
                local class = buf:char_class(pos, WORD)
                if not indent and class ~= 'whitespace' then indent = vis + ww end
                ww = ww + buf:col_of(nxt, tw) - buf:col_of(pos, tw)
                pos = nxt
                if class ~= 'word' then break end
            end
            vis = vis + ww
            if ww > max_wrap and vis > w then
                -- A long word breaks at the edge: the grapheme that crossed it starts the next row.
                local back = buf:left_inline(pos)
                vis = vis - (buf:col_of(pos, tw) - buf:col_of(back, tw))
                pos = back
                new_row(buf:col_of(pos, tw))
            end
        end
        if vis >= w then new_row(total) end
        list[#list].to = total
        return list
    end

    function View.new(buf, opts)
        return setmetatable({
            buf = buf,
            size = opts.size,
            tab_width = opts.tab_width,
            soft = opts.soft or {},
            text_width = opts.text_width or 80,
            left = 0,
            ns = gauchito.namespace(),
            cache = {},
        }, View):set_top(0, 1)
    end

    function View:top()
        local n = self.buf:line_at(self.buf:marks(self.ns, { self.anchor })[1].from)
        return n, math.min(self.k, #self:rows(n))
    end

    function View:set_top(n, k)
        if self.anchor then self.buf:unmark(self.ns, { self.anchor }) end
        local at = self.buf:bol(n)
        self.anchor, self.k = self.buf:mark(self.ns, { { from = at, to = at } })[1], k
        return self
    end

    -- `delta` rows down from the top, or up when negative.
    function View:from_top(delta)
        local n, k = self:top()
        return self:step(n, k, delta)
    end

    -- Cached until the text or the width changes.
    function View:rows(n)
        if self.soft.enable == false then
            local total = self.buf:col_of(self.buf:eol(n), self.tab_width)
            return { { from = self.left, to = math.max(total, self.left), x = 0 } }
        end

        if self.cache_version ~= self.buf.version or self.cache_width ~= self.size.width then
            self.cache, self.cache_version, self.cache_width = {}, self.buf.version, self.size.width
        end
        local cached = self.cache[n]
        if not cached then
            local w = self.size.width
            if self.soft['wrap-at-text-width'] then w = math.min(w, self.text_width) end
            cached = View.wrap(self.buf, n, w, self.tab_width, self.soft)
            self.cache[n] = cached
        end
        return cached
    end

    -- Without soft wrap, scrolls sideways as little as keeps `pos` at least `margin` columns inside.
    function View:follow_column(pos, margin)
        if self.soft.enable ~= false then return end

        local col, w = self.buf:col_of(pos, self.tab_width), self.size.width
        margin = math.min(margin, (w - 1) // 2)
        if col < self.left + margin then
            self.left = math.max(col - margin, 0)
        elseif col > self.left + w - 1 - margin then
            self.left = col - (w - 1 - margin)
        end
    end

    -- The line and row a position is on, and its column inside that row.
    function View:visual(pos)
        local n = self.buf:line_at(pos)
        local col = self.buf:col_of(pos, self.tab_width)
        local list = self:rows(n)
        for k = #list, 1, -1 do
            if col >= list[k].from then return n, k, col - list[k].from end
        end
        return n, 1, 0
    end

    -- `delta` rows down from (n, k), or up when negative, stopping at the ends of the text.
    function View:step(n, k, delta)
        while delta > 0 do
            if k < #self:rows(n) then
                k = k + 1
            elseif n < self.buf:line_count() - 1 then
                n, k = n + 1, 1
            else
                break
            end
            delta = delta - 1
        end
        while delta < 0 do
            if k > 1 then
                k = k - 1
            elseif n > 0 then
                n = n - 1
                k = #self:rows(n)
            else
                break
            end
            delta = delta + 1
        end
        return n, k
    end

    -- The byte at column `col` of row (n, k); a column past a row that wraps stays on that row.
    function View:byte_at(n, k, col)
        local list = self:rows(n)
        local row = list[k]
        local tw = self.tab_width
        local pos = self.buf:byte_of(n, row.from + col, tw)
        if k < #list and self.buf:col_of(pos, tw) >= row.to then pos = self.buf:byte_of(n, row.to - 1, tw) end
        return pos
    end

    -- `delta` rows down from `pos`, or up when negative, at the column `goal`, which is where `pos`
    -- is when nil. Answers the new position and the goal, for the next move to keep.
    function View:move(pos, delta, goal)
        local n, k, col = self:visual(pos)
        goal = goal or col
        local m, j = self:step(n, k, delta)
        return self:byte_at(m, j, goal), goal
    end

    -- Rows from the top of the view to (n, k), or nil when that is far off.
    function View:rows_from_top(n, k)
        local height = self.size.height
        local tn, tk = self:top()
        if n < tn - height or n > tn + 2 * height then return nil end
        local count = 0
        if n > tn or (n == tn and k >= tk) then
            while tn ~= n or tk ~= k do
                tn, tk = self:step(tn, tk, 1)
                count = count + 1
            end
        else
            while tn ~= n or tk ~= k do
                tn, tk = self:step(tn, tk, -1)
                count = count - 1
            end
        end
        return count
    end

    -- Scrolls so `pos` is `margin` rows from the top or the bottom, or in the middle.
    function View:align(pos, where, margin)
        local height = self.size.height
        local n, k = self:visual(pos)
        local back = ({ top = margin, center = (height - 1) // 2, bottom = height - 1 - margin })[where]
        self:set_top(self:step(n, k, -back))
    end

    -- Scrolls as little as keeps `pos` at least `margin` rows inside the view.
    function View:follow(pos, margin)
        self:follow_column(pos, 5)
        local height = self.size.height
        local n, k = self:visual(pos)
        local dist = self:rows_from_top(n, k)
        if not dist then return self:align(pos, n < (self:top()) and 'top' or 'bottom', margin) end
        if dist < margin then
            self:set_top(self:from_top(dist - margin))
        elseif dist > height - 1 - margin then
            self:set_top(self:from_top(dist - (height - 1 - margin)))
        end
    end
end

-- Pairs and text objects, by position. They walk the buffer from the cursor and stop at what they
-- find, so they cost the distance to it and never the size of the file. Each answers bytes, or nil
-- when there is nothing there.
-- Words and subwords, for the motions and the text objects alike.
local Word = {}

-- Where a subword ends inside a run of letters and digits: between `a` and the grapheme after it,
-- `b`, where a lowercase letter meets an uppercase one, as in `fooBar`, and where an acronym meets
-- a word, as in `HTTPServer`. Case is ASCII only: Lua has no Unicode case.
function Word.breaks(buf, a, b)
    if not buf:char(b):match('^%u$') then return false end
    if buf:char(a):match('^%l$') then return true end
    return buf:char(a):match('^%u$') ~= nil and buf:char(buf:right(b)):match('^%l$') ~= nil
end

local TextObject = {}
do
    -- Brackets that nest, Helix's BRACKETS (helix-core/src/match_brackets.rs); `matching` and
    -- `surrounding` read them.
    TextObject.pairs = {
        ['('] = ')',
        ['['] = ']',
        ['{'] = '}',
        ['<'] = '>',
        ['‘'] = '’',
        ['“'] = '”',
        ['«'] = '»',
        ['「'] = '」',
        ['（'] = '）',
    }
    -- The chars besides letters and digits that `word` takes as part of a word.
    TextObject.word_chars = '_'
    -- Names of pairs, as nvim-surround's: `b B r a` alias `) } ] >`, and `q` is the nearest quote
    -- and `m` the nearest pair of all, brackets or quotes.
    TextObject.aliases = { b = ')', B = '}', r = ']', a = '>' }
    TextObject.nearest = { q = { '"', "'", '`' }, m = { '"', "'", '`' } }
    for opener in pairs(TextObject.pairs) do
        table.insert(TextObject.nearest.m, opener)
    end

    function TextObject.matching(buf, pos)
        local ch = buf:char(pos)
        local closer = TextObject.pairs[ch]
        local opener
        for o, c in pairs(TextObject.pairs) do
            if c == ch then opener = o end
        end
        if not closer and not opener then return nil end
        local depth, at = 0, pos
        if closer then
            while at < buf:len() do
                local c = buf:char(at)
                if c == ch then
                    depth = depth + 1
                elseif c == closer then
                    depth = depth - 1
                end
                if depth == 0 then return at end
                at = buf:right(at)
            end
        else
            while true do
                local c = buf:char(at)
                if c == ch then
                    depth = depth + 1
                elseif c == opener then
                    depth = depth - 1
                end
                if depth == 0 then return at end
                if at == 0 then return nil end
                at = buf:left(at)
            end
        end
    end

    -- The first `ch` from `at` up to `stop`, or nil.
    local function find_ahead(buf, ch, at, stop)
        while at < stop do
            if buf:char(at) == ch then return at end
            at = buf:right(at)
        end
    end

    -- The pair of `opener` and `closer` around `pos`, as the byte of each. A quote pairs with
    -- another on the same line.
    function TextObject.surrounding(buf, pos, opener, closer)
        if opener == closer then
            local bol, eol = buf:bol(buf:line_at(pos)), buf:eol(buf:line_at(pos))
            if eol == bol then return nil end
            local left
            local at = math.min(pos, buf:left(eol))
            while true do
                if buf:char(at) == opener then
                    left = at
                    break
                end
                if at <= bol then break end
                at = buf:left(at)
            end
            if not left then return nil end
            local right = find_ahead(buf, opener, math.max(buf:right(left), pos), eol)
            if right then return left, right end
            if buf:char(pos) == opener then
                right = find_ahead(buf, opener, buf:right(pos), eol)
                if right then return pos, right end
            end
            return nil
        end
        local depth, left, at = 0, nil, pos
        while true do
            local c = buf:char(at)
            if c == closer and at ~= pos then
                depth = depth + 1
            elseif c == opener then
                if depth == 0 then
                    left = at
                    break
                end
                depth = depth - 1
            end
            if at == 0 then break end
            at = buf:left(at)
        end
        if not left then return nil end
        local right = TextObject.matching(buf, left)
        if right then return left, right end
    end

    -- The pair a char belongs to, through its alias; any other char pairs with itself, like a
    -- quote.
    function TextObject.pair_of(ch)
        ch = TextObject.aliases[ch] or ch
        if TextObject.pairs[ch] then return ch, TextObject.pairs[ch] end
        for opener, closer in pairs(TextObject.pairs) do
            if closer == ch then return opener, closer end
        end
        return ch, ch
    end

    -- The pair `name` names around `pos`, the innermost when it names several, as the byte of its
    -- opener and of its closer, and the opener and closer it is.
    function TextObject.pair(buf, pos, name)
        local best
        for _, ch in ipairs(TextObject.nearest[name] or { name }) do
            local opener, closer = TextObject.pair_of(ch)
            local l, r = TextObject.surrounding(buf, pos, opener, closer)
            if l and (not best or l > best.l) then best = { l = l, r = r, opener = opener, closer = closer } end
        end
        if best then return best.l, best.r, best.opener, best.closer end
    end

    local function line_start(buf, n)
        if n >= buf:line_count() then return buf:len() end
        return buf:bol(n)
    end

    -- The last line, skipping the empty one after a final line break.
    local function last_line(buf)
        local n = buf:line_count() - 1
        if n > 0 and buf:line(n) == '' then return n - 1 end
        return n
    end

    -- A run of one class of chars around `pos`. Around it, the blanks after it, or the ones before
    -- when there are none after.
    function TextObject.word(buf, pos, inside)
        local class = buf:char_class(pos, TextObject.word_chars)
        if class == 'eol' then return nil end
        local function same(at) return buf:char_class(at, TextObject.word_chars) == class end
        local s, e = pos, buf:right(pos)
        while s > 0 and same(buf:left(s)) do
            s = buf:left(s)
        end
        while e < buf:len() and same(e) do
            e = buf:right(e)
        end
        if not inside then
            local e2 = e
            while e2 < buf:len() and buf:char_class(e2) == 'whitespace' do
                e2 = buf:right(e2)
            end
            if e2 > e then
                e = e2
            else
                while s > 0 and buf:char_class(buf:left(s)) == 'whitespace' do
                    s = buf:left(s)
                end
            end
        end
        return s, e
    end

    local function in_subword(buf, at)
        return buf:char_class(at, TextObject.word_chars) == 'word' and buf:char(at) ~= '_'
    end

    -- A subword around `pos`, cut where the subword motions cut; around it, the `_` after it, or
    -- the one before when there is none after.
    function TextObject.subword(buf, pos, inside)
        if not in_subword(buf, pos) then return nil end

        local s, e = pos, buf:right(pos)
        while s > 0 and in_subword(buf, buf:left(s)) and not Word.breaks(buf, buf:left(s), s) do
            s = buf:left(s)
        end
        while e < buf:len() and in_subword(buf, e) and not Word.breaks(buf, buf:left(e), e) do
            e = buf:right(e)
        end

        if inside then return s, e end

        if e < buf:len() and buf:char(e) == '_' then return s, buf:right(e) end
        if s > 0 and buf:char(buf:left(s)) == '_' then return buf:left(s), e end

        return s, e
    end

    -- The lines around `pos` that are all blank or all not; around it, the blank lines after.
    function TextObject.paragraph(buf, pos, inside)
        local n = buf:line_at(pos)
        local blank = buf:line(n):match('^%s*$') ~= nil
        local first, last = n, n
        local function same(m) return (buf:line(m):match('^%s*$') ~= nil) == blank end
        while first > 0 and same(first - 1) do
            first = first - 1
        end
        while last < last_line(buf) and same(last + 1) do
            last = last + 1
        end
        if not inside then
            while last < last_line(buf) and buf:line(last + 1):match('^%s*$') do
                last = last + 1
            end
        end
        return buf:bol(first), line_start(buf, last + 1)
    end

    -- The object `kind` names around `pos`: `w` a subword, `W` a word, `p` a paragraph, or the pair
    -- `kind` names. Inside a pair leaves its two chars out.
    function TextObject.select(buf, pos, kind, inside)
        if kind == 'w' then return TextObject.subword(buf, pos, inside) end
        if kind == 'W' then return TextObject.word(buf, pos, inside) end
        if kind == 'p' then return TextObject.paragraph(buf, pos, inside) end
        local l, r = TextObject.pair(buf, pos, kind)
        if not l then return nil end
        -- A step of a char, not a byte: « and 「 take more than one.
        if inside then return buf:right(l), r end
        return l, buf:right(r)
    end
end

-- The file a buffer came from: its path, its stamp when it was last read or written (false for a
-- file that isn't there yet), and the buffer's version then. With these the four states of the
-- book's Files chapter fall out: modified is the version moving, and a change on disk is the stamp.
-- Opening, saving and reloading never copy the text into Lua.
local File = {}
do
    File.__index = File

    -- A file that isn't there opens empty, or with `opts.empty`, and saving it expects it still
    -- isn't.
    function File.open(path, opts)
        local buf, stamp = coroutine.yield({ 'read', path, buffer = true })
        if not buf then
            if stamp ~= 'missing' then return nil, stamp end
            buf, stamp = gauchito.buffer(opts and opts.empty), false
        end
        return setmetatable({ path = path, buf = buf, stamp = stamp, saved = buf.version }, File)
    end

    -- A buffer with no file yet; it gets one on its first save with a path.
    function File.new(buf) return setmetatable({ buf = buf, stamp = false, saved = buf.version }, File) end

    function File:modified() return self.buf.version ~= self.saved end

    -- Writes the buffer to its path, or to `opts.path`, which becomes its path. It is refused with
    -- `changed on disk` when someone else wrote the file since, unless `opts.force`, which also
    -- makes the missing folders.
    function File:save(opts)
        opts = opts or {}
        local path = opts.path or self.path
        if not path then return nil, 'no path' end
        local version = self.buf.version
        local request = { 'write', path, self.buf, force = opts.force, parents = opts.force }
        if not opts.force then request.expected = path == self.path and self.stamp or false end
        local stamp, err = coroutine.yield(request)
        if not stamp then return nil, err end
        self.path, self.stamp, self.saved = path, stamp, version
        return true
    end
end

-- Helix's char_is_word: letters, digits and `_`.
local WORD = '_'

local SCROLLOFF = 5
local SCROLL_LINES = 3
local WRAP = '↪ '
local RULER = { bg = 'dark-gray' }
local BLAME = { fg = 'dark-gray' }
local INDENT_GUIDE_SKIP = 1
local INSERT_CURSOR = 'bar'

-- TODO: with tree-sitter, no pair inside a string or a comment, and the pairs of each language.
local MODES = { normal = 'NOR', insert = 'INS', visual = 'VIS' }

-- `made` numbers documents as Helix's DocumentId does, and `focused` orders them by last focus.
local docs, made, focused = {}, 0, 0
local doc
local mode = 'normal'
-- Visual mode by whole lines, Vim's V: after every key each selection grows to the lines it touches.
local visual_line = false
local registers = {}
local macro, replaying
local status = {}
local queue = {}
local recording
local cwd, cwd_name = '.', '.'
-- Helix's JumpList (helix-view/src/view.rs): `current` counts the jumps before where you stand, so
-- it equals #list at the head. 30 is JUMP_LIST_CAPACITY.
local jumplist = { list = {}, current = 0, capacity = 30 }
-- Jumps are marks, so they stay on their text through any edit.
local JUMPS = gauchito.namespace()
-- Oil's folders as buffers. Each entry's name carries a mark of `ns`, and `origins` keeps which
-- entries a register holds, by the register's values.
local Oil = { ns = gauchito.namespace(), origins = setmetatable({}, { __mode = 'k' }) }
-- Language servers by name and root, and the diagnostics they publish as marks of `ns`.
local Lsp = { servers = {}, ns = gauchito.namespace() }
local screen = { width = 80, height = 22 }
-- Where the text starts on screen, past the gutter, for the mouse.
local text_left = 0
local quit = false
local pending, prompting, picking, labels
local goals, previous_goals
local last_picker
local modifications = 0

-- A notice shows for 3 seconds and an error until the next key, stacked over the right end of the
-- text above the status line, the newest lowest, as Neovim's message window.
local function notify(text)
    local message = { text = text }
    table.insert(status, message)
    coroutine.yield(coroutine.create(function()
        coroutine.yield({ 'sleep', 3000 })
        for i, other in ipairs(status) do
            if other == message then
                table.remove(status, i)
                break
            end
        end
        coroutine.yield({ 'post', { kind = 'tick' } })
    end))
end
local function fail(text) table.insert(status, { text = text, error = true }) end

---------------------------------------------------------------------------------------------------
-- Ranges, the Helix way: at least one grapheme wide, and the cursor is the grapheme before `head`
-- when the range faces forward.

local function range(anchor, head) return { anchor = anchor, head = head } end
local function from(r) return math.min(r.anchor, r.head) end
local function to(r) return math.max(r.anchor, r.head) end

local function cursor(buf, r)
    if r.head > r.anchor then return buf:left(r.head) end
    return r.head
end

local function put_cursor(buf, r, pos, extend)
    if not extend then return range(pos, pos) end
    local anchor = r.anchor
    if r.head >= r.anchor and pos < r.anchor then
        anchor = buf:right(r.anchor)
    elseif r.head < r.anchor and pos >= r.anchor then
        anchor = buf:left(r.anchor)
    end
    if anchor <= pos then return range(anchor, buf:right(pos)) end
    return range(anchor, pos)
end

local function ranges() return doc.sel.ranges, doc.sel.primary end

local function set(rs, primary)
    local buf = doc.buf
    for i, r in ipairs(rs) do
        if r.anchor == r.head and r.head < buf:len() then rs[i] = range(r.head, buf:right(r.head)) end
    end
    doc.sel:set(rs, primary)
end

local function settle() set(ranges()) end

local function each(f)
    local rs, primary = ranges()
    for i, r in ipairs(rs) do
        rs[i] = f(r, i) or r
    end
    set(rs, primary)
end

local function fragment(r) return doc.buf:slice(from(r), to(r)) end

local function fragments()
    local values = {}
    for i, r in ipairs(doc.sel.ranges) do
        values[i] = fragment(r)
    end
    return values
end

local function line_start(buf, n)
    if n >= buf:line_count() then return buf:len() end
    return buf:bol(n)
end

-- The lines a range touches, Helix's `line_range`.
local function lines_of(buf, r)
    local last = r.anchor == r.head and to(r) or math.max(buf:left(to(r)), from(r))
    return buf:line_at(from(r)), buf:line_at(last)
end

-- The last line, skipping the empty one after a final line break.
local function last_line(buf)
    local n = buf:line_count() - 1
    if n > 0 and buf:line(n) == '' then return n - 1 end
    return n
end

local function graphemes(buf, p, q)
    local n = 0
    while p < q do
        p = buf:right(p)
        n = n + 1
    end
    return n
end

---------------------------------------------------------------------------------------------------
-- Edits and their history. Every change goes through `edit`, which remembers how to undo it; an
-- undo step is everything one command did, or one stay in insert mode.

local function edit(changes, nobody)
    if #changes == 0 then return {} end
    local spans = doc.history:edit(changes, not nobody and doc.sel or nil)
    modifications = modifications + 1
    doc.modification = modifications
    return spans
end

local function commit() doc.history:commit() end

local function walk_history(steps, step, edge)
    for _ = 1, steps do
        local rs, primary = step(doc.history)
        if not rs then return notify(edge) end
        set(rs, primary)
    end
end

local function undo(steps) walk_history(steps, History.undo, 'Already at oldest change') end
local function redo(steps) walk_history(steps, History.redo, 'Already at newest change') end
-- Replaces every range with what `f` returns for it, and selects what went in.
local function replace_each(f)
    local rs, primary = ranges()
    local changes = {}
    for i, r in ipairs(rs) do
        local text = f(r, i)
        changes[i] = { from(r), to(r), text or fragment(r) }
    end
    local spans = edit(changes)
    for i, s in ipairs(spans) do
        if rs[i].head >= rs[i].anchor then
            rs[i] = range(s[1], s[2])
        else
            rs[i] = range(s[2], s[1])
        end
    end
    set(rs, primary)
end

---------------------------------------------------------------------------------------------------
-- Documents

-- The indentation for a new line under `line`, Helix's indent_level_for_line in the unit.
local function indent_like(d, line)
    local lead = line:match('^[ \t]*')
    local cols = 0
    for i = 1, #lead do
        if lead:sub(i, i) == ' ' then
            cols = cols + 1
        else
            cols = cols + d.tw - cols % d.tw
        end
    end
    local unit = d.unit == '\t' and d.tw or #d.unit
    return d.unit:rep(cols // unit)
end

local function settings(path, buf)
    local language = languages.of(path, buf:line(0))
    local indent = language and language.indent
    local tw = indent and indent['tab-width'] or 4
    local unit = indent and indent.unit or '\t'
    local ec = path and coroutine.yield({ 'editorconfig', path }) or {}
    tw = tonumber(ec.tab_width) or tw
    local guess = buf:indent()
    if ec.indent_style == 'tab' then
        unit = '\t'
    elseif ec.indent_style == 'space' then
        unit = string.rep(' ', tonumber(ec.indent_size) or tw)
    elseif guess then
        unit = guess.style == 'tabs' and '\t' or string.rep(' ', guess.size)
    end
    local comment = language and (language['comment-token'] or (language['comment-tokens'] or {})[1])
    return tw, unit, comment, language
end

local function relative(path)
    if path:sub(1, #cwd + 1) == cwd .. '/' then return path:sub(#cwd + 2) end
    return path
end

-- What git says of a file.
local Git = {}

function Git.branch(path)
    local dir = path and path:match('^(.*)/[^/]*$') or '.'
    local out = coroutine.yield({ 'run', 'git', 'rev-parse', '--abbrev-ref', 'HEAD', cwd = dir })
    if out and out.code == 0 then return (out.stdout:gsub('%s+$', '')) end
end

-- Who last touched line `n` of `d` and when, as gitsigns shows it, after the cursor rested there
-- half a second: `d.blame` is { line, version, text }, and a tick says when the text came. The
-- buffer goes to git as it is, so a line not saved yet reads as not committed.
function Git.blame(d, n)
    local key = d.blame
    if key and key.line == n and key.version == d.buf.version then return end
    if key and key.job then coroutine.yield({ 'cancel', key.job }) end

    local blame = { line = n, version = d.buf.version }
    d.blame = blame
    if not d.file.path or not d.branch then return end

    blame.job = coroutine.create(function()
        coroutine.yield({ 'sleep', 500 })
        local path = d.file.path
        local out = coroutine.yield({
            'run', 'git', 'blame', '--porcelain', '-L', (n + 1) .. ',' .. (n + 1), '--contents', '-', '--', path:match('[^/]+$'),
            input = d.buf,
            cwd = path:match('^(.*)/[^/]*$') or '.',
        })
        blame.job = nil
        if not out or out.code ~= 0 then return end

        local sha = out.stdout:match('^(%x+)')
        local author = out.stdout:match('\nauthor ([^\n]*)')
        local time = tonumber(out.stdout:match('\nauthor%-time (%d+)'))
        local summary = out.stdout:match('\nsummary ([^\n]*)')
        if not sha or sha:match('^0+$') then
            blame.text = 'Not committed yet'
        elseif author and time then
            blame.text = author .. ', ' .. os.date('%Y-%m-%d', time) .. ' - ' .. (summary or '')
        end
        coroutine.yield({ 'post', { kind = 'tick' } })
    end)
    coroutine.yield(blame.job)
end

local function new_doc(file)
    local buf, path = file.buf, file.path
    local d = {
        file = file,
        buf = buf,
        sel = gauchito.selection(buf),
        name = path and relative(path) or '[scratch]',
    }
    d.history = History.new(d.buf, d.sel)
    d.tw, d.unit, d.comment, d.language = settings(path, buf)
    d.pairs = languages.pairs(d.language)
    d.view = View.new(buf, {
        size = screen,
        tab_width = d.tw,
        soft = d.language and d.language['soft-wrap'],
        text_width = d.language and d.language['text-width'],
    })
    d.newline = ({ crlf = '\r\n', cr = '\r' })[buf:line_ending()] or '\n'
    d.branch = Git.branch(path)
    made, focused = made + 1, focused + 1
    d.id, d.focused = made, focused
    table.insert(docs, d)
    d.history.changed = function(edits) Lsp.changed(d, edits) end
    Lsp.attach(d)
    return d
end

local function focus(d)
    if doc and doc ~= d then
        commit()
        doc.accessed = true
        for _, other in ipairs(docs) do
            other.previous = nil
        end
        doc.previous = true
    end
    doc = d
    focused = focused + 1
    d.focused = focused
    set(ranges())
end

local function open(path)
    path = relative(path)
    for _, d in ipairs(docs) do
        if d.file.path == path then return d end
    end
    local file, err = File.open(path, { empty = '\n' })
    if not file then
        if err == 'not utf-8' then err = path .. ': ' .. err end
        return nil, err
    end
    return new_doc(file)
end

-- Helix's buffer_close: its jumps go, and the text goes to the buffer focused last before it, or
-- to an empty one when it was the only one.
local function close_doc(d)
    local kept, current = {}, 0
    for i, j in ipairs(jumplist.list) do
        if j.doc ~= d then
            table.insert(kept, j)
            if i <= jumplist.current then current = current + 1 end
        end
    end
    jumplist.list, jumplist.current = kept, current

    for i, other in ipairs(docs) do
        if other == d then
            table.remove(docs, i)
            break
        end
    end

    Lsp.detach(d)

    if doc ~= d then return end

    local last
    for _, other in ipairs(docs) do
        if not last or other.focused > last.focused then last = other end
    end

    doc = nil
    focus(last or new_doc(File.new(gauchito.buffer('\n'))))
end

local function modified(d) return d.history:modified() end

local function unsaved()
    local names = {}
    for _, d in ipairs(docs) do
        if modified(d) then table.insert(names, '"' .. d.name .. '"') end
    end
    return names
end

-- Helix trims on write when trim-trailing-whitespace and trim-final-newlines are on.
local function trim(d)
    local buf, changes = d.buf, {}
    for _, span in ipairs(coroutine.yield({ 'search', buf, '(?mR)[ \t]+$' })) do
        table.insert(changes, { span.from, span.to, '' })
    end
    local len, start = buf:len(), buf:len()
    while start > 0 and buf:char(buf:left(start)):match('[\r\n]') do
        start = buf:left(start)
    end
    if len - start > #d.newline then
        local cut = start + #d.newline
        local last = changes[#changes]
        if not (last and last[2] > cut) then table.insert(changes, { cut, len, '' }) end
    end
    edit(changes)
end

local function write(d, path, force)
    if d.dir then return Oil.apply() end
    path = path and relative(path) or d.file.path
    if not path then return nil, 'cannot write a buffer without a filename' end
    local was = doc
    doc = d
    Lsp.actions_on_save(d)
    if d.language and d.language['auto-format'] then Lsp.format(d) end
    trim(d)
    commit()
    doc = was
    local buf = d.buf
    local renamed = path ~= d.file.path
    local ok, err = d.file:save({ path = path, force = force })
    if not ok then
        if err == 'changed on disk' then err = "file modified by an external process, use 'write over changes on disk'" end
        return nil, err
    end
    if renamed then
        d.name = path
        d.tw, d.unit, d.comment, d.language = settings(path, buf)
        d.pairs = languages.pairs(d.language)
        d.view.tab_width = d.tw
        d.view.soft = d.language and d.language['soft-wrap'] or {}
        d.view.text_width = d.language and d.language['text-width'] or 80
    end
    d.history:mark_saved()
    Lsp.saved(d)
    local size, unit = buf:len(), 1
    local units = { 'B', 'KiB', 'MiB', 'GiB' }
    while unit < #units and size >= 1024 do
        size, unit = size / 1024, unit + 1
    end
    local shown = unit == 1 and tostring(size) or string.format('%.1f', size)
    return string.format("'%s' written, %dL %s%s", d.name, buf:line_count(), shown, units[unit])
end

---------------------------------------------------------------------------------------------------
-- Registers

-- `*` is the system clipboard.
local function read_register(name)
    if name == '*' then return { gauchito.clipboard.get() } end
    return registers[name] or {}
end

local function write_register(name, values)
    if doc.dir then Oil.remember(values) end
    if name == '*' then
        gauchito.clipboard.set(table.concat(values, doc.newline))
        return
    end
    registers[name] = values
end

---------------------------------------------------------------------------------------------------
-- Searching

local Search = {}

-- Matches of `regex` from `from` to `to`, the whole text by default, with Helix's smart case and
-- `^` and `$` at every line, and the regex's error when it doesn't parse.
function Search.matches(regex, from_pos, to_pos)
    if regex == '' then return {} end
    regex = (regex:find('%u') and '(?m)' or '(?mi)') .. regex
    local spans, err = coroutine.yield({ 'search', doc.buf, regex, from_pos, to_pos })
    return spans or {}, err
end

-- A mark keeps from and to; `data` says whether the range faced backward and the column of its
-- cursor. A jump whose text was deleted lands on that column of the line where the text was, as
-- Vim keeps a jump in deleted lines on the first line after them.
function jumplist.ranges(j)
    local buf = j.doc.buf
    local rs = {}
    for i, m in ipairs(buf:marks(JUMPS, j.ids)) do
        if m.from == m.to and m.data.wide then
            local pos = buf:byte_of(buf:line_at(m.from), m.data.col, j.doc.tw)
            rs[i] = range(pos, pos)
        elseif m.data.backward then
            rs[i] = range(m.to, m.from)
        else
            rs[i] = range(m.from, m.to)
        end
    end
    return rs
end

function jumplist.here(j)
    if j.doc ~= doc or j.primary ~= doc.sel.primary then return false end
    local rs, now = jumplist.ranges(j), doc.sel.ranges
    if #rs ~= #now then return false end
    for i, r in ipairs(rs) do
        if r.anchor ~= now[i].anchor or r.head ~= now[i].head then return false end
    end
    return true
end

-- Where you stand goes on the list, after cutting what was ahead, unless it is the last jump
-- already. Answers how many old jumps fell off the front.
function jumplist.push()
    local list = jumplist.list
    for i = #list, jumplist.current + 1, -1 do
        list[i].doc.buf:unmark(JUMPS, list[i].ids)
        list[i] = nil
    end
    if list[#list] and jumplist.here(list[#list]) then return 0 end
    local fell = 0
    while #list >= jumplist.capacity do
        local old = table.remove(list, 1)
        old.doc.buf:unmark(JUMPS, old.ids)
        fell = fell + 1
    end
    local buf = doc.buf
    local marks = {}
    for i, r in ipairs(doc.sel.ranges) do
        local data = {
            backward = r.anchor > r.head,
            wide = to(r) > from(r),
            col = buf:col_of(cursor(buf, r), doc.tw),
        }
        marks[i] = { from = from(r), to = to(r), data = data }
    end
    table.insert(list, { doc = doc, ids = doc.buf:mark(JUMPS, marks), primary = doc.sel.primary })
    jumplist.current = #list
    return fell
end

-- JumpList::backward and ::forward. Going back from the head saves where you are first, and a jump to
-- where you already stand skips one more.
function jumplist.step(dir, count)
    local list = jumplist.list
    if dir > 0 then
        if jumplist.current + count >= #list then return end
        jumplist.current = jumplist.current + count
        return list[jumplist.current + 1]
    end
    if jumplist.current < count then return end
    local target = jumplist.current - count
    if jumplist.current == #list then target = math.max(target - jumplist.push(), 0) end
    jumplist.current = target
    if not list[target + 1] then return end
    if jumplist.here(list[target + 1]) then
        if target == 0 then return end
        jumplist.current = target - 1
    end
    return list[jumplist.current + 1]
end

---------------------------------------------------------------------------------------------------
local function margin() return math.min(SCROLLOFF, math.floor((screen.height - 1) / 2)) end

local function primary_cursor() return cursor(doc.buf, doc.sel.ranges[doc.sel.primary]) end
local function align(where) doc.view:align(primary_cursor(), where, margin()) end
local function follow_cursor() doc.view:follow(primary_cursor(), margin()) end

---------------------------------------------------------------------------------------------------
-- Drawing

local width = gauchito.width
local pad = ui.pad

local SELECTED = { reverse = true }
local INSERTING = { underline = true }

-- What a small terminal pushes off the top or the left isn't drawn.
local function put(f, x, y, text, marked)
    if x < 0 or y < 0 then return end
    f:text(x, y, text, marked and SELECTED or nil)
end

-- Bottom right, above row `bottom` when it fits, like helix-term/src/ui/info.rs.
local function infobox(f, title, items, text_width, bottom)
    local kw, tw = 0, 0
    for _, item in ipairs(items) do
        kw = math.max(kw, width(item[1]))
        tw = math.max(tw, width(item[2]))
    end
    local w = math.min((text_width or kw + 2 + tw) + 4, f.w)
    local y = math.max(bottom - #items - 2, 0)
    local inner = ui.box(f:region(f.w - w, y, w, math.min(#items + 2, bottom - y)), title)
    for i = 1, inner.h do
        inner:text(1, i - 1, pad(items[i][1], kw) .. '  ' .. items[i][2])
    end
end

local function cursor_shape() return mode == 'insert' and INSERT_CURSOR or 'block' end

-- A menu as blink.cmp draws it in the old ~/.config/nvim: rounded, its left edge on cell `x`, under
-- row `y` or over it when there is no room, ten rows at most. An item is { label, kind, positions },
-- the kind with its icon after the labels and `positions` the bytes of the label that matched.
-- Answers the offset, for the next draw to keep.
local draw_menu
do
    -- blink.cmp's default kind_icons.
    local ICONS = {
        Text = '󰉿',
        Method = '󰊕',
        Function = '󰊕',
        Constructor = '󰒓',
        Field = '󰜢',
        Variable = '󰆦',
        Property = '󰖷',
        Class = '󱡠',
        Interface = '󱡠',
        Struct = '󱡠',
        Module = '󰅩',
        Unit = '󰪚',
        Value = '󰦨',
        Enum = '󰦨',
        EnumMember = '󰦨',
        Keyword = '󰻾',
        Constant = '󰏿',
        Snippet = '󱄽',
        Color = '󰏘',
        File = '󰈔',
        Reference = '󰬲',
        Folder = '󰉋',
        Event = '󱐋',
        Operator = '󰪚',
        TypeParameter = '󰬛',
    }
    -- blink.cmp's menu.max_height.
    local MAX_HEIGHT = 10

    local function kind_of(item) return ICONS[item.kind] .. ' ' .. item.kind end

    local function draw_item(r, item, chosen, label_width)
        local style = chosen and SELECTED or nil
        r:text(0, 0, string.rep(' ', r.w), style)
        r:text(1, 0, item.label, style)
        for _, p in ipairs(item.positions or {}) do
            local x = 1 + width(item.label:sub(1, p))
            r:text(x, 0, item.label:match(utf8.charpattern, p + 1), { bold = true })
        end
        if item.kind then r:text(2 + label_width, 0, kind_of(item), style) end
    end

    function draw_menu(f, x, y, items, choice, offset)
        local label_width, kind_width = 0, 0
        for _, item in ipairs(items) do
            label_width = math.max(label_width, width(item.label))
            if item.kind then kind_width = math.max(kind_width, width(kind_of(item)) + 1) end
        end

        local inner = 1 + label_width + 1 + kind_width
        local h = math.min(#items, MAX_HEIGHT)
        local box = ui.box(ui.popup(f, x - 1, y, inner + 2, h + 2))

        local function row(r, i, chosen) draw_item(r, items[i], chosen, label_width) end

        return ui.list(box, #items, choice, offset, row)
    end
end

-- Completion as blink.cmp was set up in the old ~/.config/nvim: the words of every open buffer and
-- the paths of a folder, with the menu's left edge on the cursor, as blink's align_to = 'cursor'.
local completion = { open = false, items = {}, hits = {}, choice = 1, offset = 0 }

function completion.draw(f, cx, cy)
    if not completion.open then return end

    local shown = {}
    for i, hit in ipairs(completion.hits) do
        local item = completion.items[hit.index]
        shown[i] = { label = item.label, kind = item.kind, positions = hit.positions }
    end

    completion.offset = draw_menu(f, cx, cy, shown, completion.choice, completion.offset)
end

-- What a range paints. In insert mode every cursor is a point: the primary is the terminal's bar
-- alone, and each other one an underline on the char after it. A cursor on a line break covers
-- it, so `f:line` paints the cell after the line.
local function painted(buf, r, primary, eol)
    if mode == 'insert' then
        if primary then return 0, 0 end
        local c = cursor(buf, r)
        if c == eol then return c, c + 1 end
        return c, buf:right(c)
    end
    if r.anchor == eol and r.head == eol then return eol, eol + 1 end
    return from(r), to(r)
end

local function spans_on(buf, rs, primary, bol, eol)
    local spans = {}
    for i, r in ipairs(rs) do
        local s, e = painted(buf, r, i == primary, eol)
        if e > bol and s <= eol and s < e then
            local style = mode == 'insert' and INSERTING or SELECTED
            table.insert(spans, { from = math.max(s, bol), to = e, style = style })
        end
    end
    return spans
end

-- Helix doesn't count the empty line after a final line break.
local function digits(buf)
    local count = buf:line_count()
    if buf:bol(count - 1) == buf:len() then count = count - 1 end
    return math.max(#tostring(count), 1)
end

-- Each range grown to the whole lines it touches, as visual line mode shows and hands them over.
local function line_ranges(buf, rs)
    local grown = {}
    for i, r in ipairs(rs) do
        local first, last = lines_of(buf, r)
        local s, e = buf:bol(first), line_start(buf, last + 1)
        grown[i] = r.head >= r.anchor and range(s, e) or range(e, s)
    end
    return grown
end

local function draw_text(f, d, gutter, primary_cursor)
    local buf = d.buf
    local numbers = digits(buf)
    local rs = d.sel.ranges
    if mode == 'visual' and visual_line and d == doc then rs = line_ranges(buf, rs) end
    local current = buf:line_at(primary_cursor)
    local unit = d.unit == '\t' and d.tw or #d.unit
    local function number(g, n, k)
        if k > 1 then return end
        local label
        if buf:bol(n) == buf:len() then
            label = '~'
        elseif mode ~= 'insert' and n ~= current then
            label = tostring(math.abs(n - current))
        else
            label = tostring(n + 1)
        end
        g:text(1 + numbers - #label, 0, label)
    end
    local function decorate(text, n, k, row, y)
        local rows = d.view:rows(n)
        local indicator = d.view.soft['wrap-indicator'] or WRAP
        if k > 1 then text:text(row.x - gauchito.width(indicator), y, indicator) end
        -- The language's rulers, each the number of a column from 1, in the cells of this row.
        for _, ruler in ipairs(d.language and d.language.rulers or {}) do
            local x = row.x + ruler - 1 - row.from
            if ruler - 1 >= row.from and x < text.w then text:region(x, y, 1, 1):style(RULER) end
        end
        if k == 1 then
            local bol = buf:bol(n)
            if buf:first_non_ws(bol) < buf:eol(n) then
                for col = unit * INDENT_GUIDE_SKIP, buf:col_of(buf:first_non_ws(bol), d.tw) - 1, unit do
                    text:text(col, y, '│')
                end
            end
        end
        -- After the end of a line, as Neovim's virtual text: its worst diagnostic, and on the
        -- cursor's line who last touched it. Neither shows while typing.
        if k == #rows and mode ~= 'insert' then
            local x = row.x + buf:col_of(buf:eol(n), d.tw) - row.from + 1
            local worst = Lsp.worst_on(d, n)
            if worst then
                local shown = '◦ ' .. worst.message:match('[^\n]*')
                text:text(x, y, shown, Lsp.STYLES[worst.severity])
                x = x + width(shown) + 1
            end
            if n == current and d.blame and d.blame.line == n and d.blame.text then
                text:text(x, y, '◦ ' .. d.blame.text, BLAME)
            end
        end
        local w = k == #rows and text.w - row.x or row.to - row.from
        for _, label in ipairs(labels or {}) do
            if buf:line_at(label.pos) == n then
                local col = buf:col_of(label.pos, d.tw)
                if col >= row.from and col < row.from + w then
                    text:text(row.x + col - row.from, y, label.text:sub(#label.typed + 1), label.style)
                end
            end
        end
    end
    return ui.pane(f, d.view, {
        gutter = gutter,
        at = primary_cursor,
        spans = function(n)
            local spans = Lsp.spans_on(d, n)
            for _, span in ipairs(spans_on(buf, rs, d.sel.primary, buf:bol(n), buf:eol(n))) do
                table.insert(spans, span)
            end
            return spans
        end,
        number = number,
        decorate = decorate,
    })
end

local function statusline(f, d, primary_cursor, y)
    local buf = d.buf
    local line = buf:line_at(primary_cursor)
    local col = graphemes(buf, buf:bol(line), primary_cursor) + 1
    local left = ' '
        .. (mode == 'visual' and visual_line and 'V-L' or MODES[mode])
        .. '  '
        .. cwd_name
        .. ' '
        .. d.name
        .. ' '
        .. (d.branch or '')
        .. ' '
        .. (modified(d) and '[+]' or '   ')
    -- lualine's encoding, progress and location: Top and Bot at the ends, a percentage between.
    local last = math.max(buf:line_count() - (buf:bol(buf:line_count() - 1) == buf:len() and 1 or 0), 1)
    local progress = line == 0 and 'Top' or line + 1 >= last and 'Bot' or string.format('%d%%', (line + 1) * 100 // last)
    local right = string.format(' utf-8 %s %d:%d ', progress, line + 1, col)
    if recording then right = ' [@]' .. right end
    if pending then right = ' ' .. pending.keys .. right end
    ui.bar(f, y, left, right)

    -- How many diagnostics of each severity, as lualine shows them without icons.
    local counts, x = Lsp.counts(d), width(left) + 1
    for _, severity in ipairs({ 'error', 'warning', 'info', 'hint' }) do
        if counts[severity] then
            local text = severity:sub(1, 1):upper() .. ':' .. counts[severity]
            f:text(x, y, text, Lsp.STYLES[severity])
            x = x + width(text) + 1
        end
    end
end

local function draw_preview(f, shown)
    if shown.buf then
        local pb = shown.buf
        local view = View.new(pb, { size = { width = f.w - 2, height = f.h }, tab_width = shown.tw or 4 })
        -- Helix's render_preview: the line in the middle of the panel, highlighted across it.
        if shown.line then view:set_top(view:step(shown.line, 1, -(f.h // 2))) end
        ui.pane(f:region(1, 0, f.w - 2, f.h), view, {
            decorate = function(text, n, k, row, y)
                if k > 1 then text:text(row.x - 2, y, WRAP) end
                if n == shown.line then text:region(0, y, text.w, 1):style(SELECTED) end
            end,
        })
    elseif shown.text then
        f:text(1, 0, shown.text)
    end
end

-- A popup picker sits over the text near the top, as wide as its longest item, as Zed's command
-- palette; any other covers the text, with a preview beside it when there is room.
local function draw_picker(f, h)
    local p = picking

    if p.popup then
        local longest = 0
        for _, item in ipairs(p.items) do
            longest = math.max(longest, width(item.label))
        end
        local w = math.min(longest + 8, f.w)
        local rows = math.min(math.max(#p.matches, 1) + 4, h - 1)
        local x = (f.w - w) // 2
        local cx, cy = p:draw(ui.box(f:region(x, 1, w, rows)), SELECTED)
        return x + cx + 1, 1 + cy + 1
    end

    local preview = f.w >= 72 and p.preview
    local lw = preview and f.w // 2 or f.w
    local cx, cy = p:draw(ui.box(f:region(0, 0, lw, h)), SELECTED)
    if preview then
        local item = p.matches[p.cursor]
        local shown = item and preview(item)
        local pinner = ui.box(f:region(lw, 0, f.w - lw, h))
        if shown then draw_preview(pinner, shown) end
    end
    return cx + 1, cy + 1
end

-- On the last row, where the text it speaks of stays in view; or, with `at`, in a box: by the
-- cursor at `cx`, `cy` for 'cursor', under it when it fits, and at the top center for 'center'.
local function draw_prompt(f, cx, cy)
    local p = prompting
    if not p.at then
        local y = f.h - 1
        return p:draw(f:region(0, y, f.w, 1)), y
    end

    local w = math.min(math.max(width(p.label .. p.line.text) + 4, 32), f.w)
    local x, y = (f.w - w) // 2, 1
    if p.at == 'cursor' and cx then
        x = math.max(math.min(cx, f.w - w), 0)
        y = cy + 4 <= f.h and cy + 1 or math.max(cy - 3, 0)
    end

    return x + 1 + p:draw(ui.box(f:region(x, y, w, 3))), y + 1
end

-- The file tree on the left, as nvim-tree draws it: folders first, an open folder's entries under
-- it, one step in for each level. `entries[dir]` lists what is in each open folder, `open` says
-- which are open, the root '' always, and `at` is the path the cursor is on, or was on the row
-- `row` before it went away.
-- The last row is there only while the command line or a message needs it, as nvim's
-- cmdheight = 0; the statusline sits on the row above it, or on the last one.
-- A popup becomes a buffer of its own in a box by the cursor, to move in, select and copy from with
-- the keys of any buffer. `q`, esc or C-c closes it.
function Lsp.enter(shown)
    local under = doc
    local d = new_doc(File.new(gauchito.buffer(table.concat(shown, '\n'))))
    d.name = '[popup]'
    d.float = { under = under, size = { width = 1, height = 1 } }
    d.view = View.new(d.buf, { size = d.float.size, tab_width = d.tw })
    focus(d)
end

function Lsp.leave()
    local under = doc.float.under
    close_doc(doc)
    focus(under)
end

-- The popup's buffer in its box by the cell `cx`, `cy`, as wide as its longest line and as tall as
-- its rows, up to half the screen. Answers the cell of its cursor.
function Lsp.draw_float(f, cx, cy)
    local d, size = doc, doc.float.size
    local buf = d.buf

    local w = 1
    for n = 0, buf:line_count() - 1 do
        w = math.max(w, width(buf:line(n)) + 1)
    end
    size.width = math.max(math.min(w, f.w - 2), 1)

    local rows = 0
    for n = 0, buf:line_count() - 1 do
        rows = rows + #d.view:rows(n)
    end
    size.height = math.max(math.min(rows, f.h // 2), 1)

    local primary = cursor(buf, d.sel.ranges[d.sel.primary])
    d.view:follow(primary, 0)

    -- Where `ui.popup` puts a box of this size.
    local bw, bh = math.min(size.width + 2, f.w), math.min(size.height + 2, f.h)
    local left = math.max(math.min(cx - 1, f.w - bw), 0)
    local top = cy + 1 + bh <= f.h and cy + 1 or math.max(cy - bh, 0)

    local x, y = ui.pane(ui.box(ui.popup(f, cx - 1, cy, bw, bh)), d.view, {
        at = primary,
        spans = function(n) return spans_on(buf, d.sel.ranges, d.sel.primary, buf:bol(n), buf:eol(n)) end,
    })
    if x then return left + 1 + x, top + 1 + y end
end

local function render()
    local f = gauchito.frame()
    local d = doc.float and doc.float.under or doc
    local gutter = 2 + digits(d.buf)

    local primary = cursor(d.buf, d.sel.ranges[d.sel.primary])

    local bar = f.h - 1
    if prompting and not prompting.at then bar = f.h - 2 end

    text_left = gutter
    screen.width, screen.height = math.max(f.w - gutter, 1), math.max(bar, 1)
    if not doc.float then follow_cursor() end

    local cx, cy
    if not picking or picking.popup then
        cx, cy = draw_text(f:region(0, 0, f.w, screen.height), d, gutter, primary)
    end


    -- Inside a popup the status line speaks of the popup.
    statusline(f, doc, cursor(doc.buf, doc.sel.ranges[doc.sel.primary]), bar)
    if mode == 'insert' and cx then completion.draw(f, cx, cy) end
    if mode == 'insert' and cx and Lsp.signed then Lsp.draw_signature(f, cx, cy) end

    local row = bar - 1
    for i = #status, 1, -1 do
        if row < 0 then break end
        local text = status[i].text:gsub('%s+', ' ')
        while width(text) > f.w - 4 and #text > 0 do
            text = text:sub(1, utf8.offset(text, -1) - 1)
        end
        local x = f.w - width(text) - 2
        f:region(x, row, width(text) + 2, 1):clear()
        f:text(x + 1, row, text, status[i].error and Lsp.STYLES.error or nil)
        row = row - 1
    end
    if Lsp.shown and cx and not picking and not prompting and not doc.float then Lsp.draw_hover(f, cx, cy) end
    if doc.float and cx and not picking and not prompting then
        cx, cy = Lsp.draw_float(f, cx, cy)
    end
    if pending and pending.info then infobox(f, pending.info.title, pending.info.items, pending.info.width, bar) end

    local shape = cursor_shape()
    if picking then
        cx, cy = draw_picker(f, bar)
        shape = 'bar'
    end
    if prompting then
        cx, cy = draw_prompt(f, cx, cy)
        shape = 'bar'
    end
    if cx then f:cursor(cx, cy, shape) end
    f:draw()
end

---------------------------------------------------------------------------------------------------
-- Input

local function shown(name)
    if #name > 1 then return '<' .. name .. '>' end
    return name
end

-- What every reader of keys takes as giving up, sent to them all when gau has to quit.
local CANCEL = { kind = 'key', code = 'char', ch = 'c', ctrl = true, alt = false, shift = false }

-- The next key, or with `mouse` also the next click, drag, scroll or paste. Only the main loop asks
-- for the mouse, so a command that reads keys never sees it; a paste goes into an open prompt or
-- picker instead.
local function next_event(mouse)
    while #queue > 0 do
        local key = table.remove(queue, 1)
        if key.kind ~= 'replayed' then return key end
        replaying = false
    end
    if quit then return CANCEL end
    render()
    while true do
        local event = coroutine.yield({ 'input' })
        if event.kind == 'key' then
            if recording then table.insert(recording.keys, event) end
            return event
        elseif event.kind == 'signal' then
            quit = true
            return CANCEL
        elseif event.kind == 'error' then
            fail(event.message)
            render()
        elseif event.kind == 'lsp' then
            local ok, err = pcall(Lsp.receive, event)
            if not ok then fail(tostring(err)) end
            render()
        elseif event.kind == 'files' and mouse then
            return event
        elseif event.kind == 'resize' or event.kind == 'files' or event.kind == 'tick' then
            render()
        elseif event.kind == 'mouse' and mouse and event.action ~= 'move' then
            return event
        elseif event.kind == 'found' then
            -- A search that was replaced may have posted already: only the current one counts.
            if picking and event.job == picking.job then
                picking:found(event.found)
                render()
            end
        elseif event.kind == 'filled' then
            if picking and event.reading == picking.reading then
                picking:add(event.items)
                render()
            end
        elseif event.kind == 'paste' then
            if prompting then
                prompting:paste(event.text)
            elseif picking then
                picking:paste(event.text)
            elseif mouse then
                return event
            end
            render()
        end
    end
end

local function next_key() return next_event(false) end

-- The char a key types, as `f`, `t` and `r` take it.
local function char_of(key)
    if key.code == 'enter' then return doc.newline end
    if key.code == 'tab' then return '\t' end
    if keymap.name(key) == 'C-c' then return nil end
    return key.ch
end

local function next_char() return char_of(next_key()) end

local function prompt(label, opts)
    opts = opts or {}
    local p = Prompt.new({ label = label, text = opts.text, change = opts.change, at = opts.at })
    prompting = p
    while true do
        local done = p:feed(next_key())
        if done == 'cancel' or quit then
            prompting = nil
            if opts.cancel then opts.cancel() end
            return nil
        elseif done == 'accept' then
            prompting = nil
            return p.line.text
        end
    end
end

local function picker(opts)
    local p = Picker.new(opts)
    p.preview, p.popup = opts.preview, opts.popup
    picking = p
    last_picker = opts
    while true do
        local key = next_key()
        local done, item = p:feed(key)
        if done == 'cancel' or quit then
            p:stop()
            picking = nil
            return
        elseif done == 'accept' then
            p:stop()
            picking = nil
            if item then opts.accept(item) end
            return
        end
    end
end

local previews = {}

local function file_preview(path, line)
    local cached = previews[path]
    if not cached then
        local buf, err = coroutine.yield({ 'read', path, buffer = true })
        if buf then
            cached = { buf = buf, tw = (settings(path, buf)) }
        else
            cached = { text = err == 'not utf-8' and '<Binary file>' or '<' .. err .. '>' }
        end
        previews[path] = cached
    end
    return { buf = cached.buf, tw = cached.tw, text = cached.text, line = line }
end

---------------------------------------------------------------------------------------------------
-- Word motions, as Vim's. A word is a run of one class of chars, letters and digits or punctuation,
-- and a subword also ends at `_` and where `Word.breaks` says, so `fooBar_baz` is three and
-- `HTTPServer` two; between them, blanks, where a subword counts `_` too. An empty line is a word
-- of its own, as in Vim.

do
    function Word.is_space(class) return class == 'whitespace' or class == 'eol' end

    local function is_blank(buf, pos, sub)
        if Word.is_space(buf:char_class(pos, WORD)) then return true end
        return sub and buf:char(pos) == '_'
    end

    function Word.empty_line(buf, pos) return buf:char_class(pos) == 'eol' and pos == buf:bol(buf:line_at(pos)) end

    -- Whether `a` and the grapheme after it, `b`, are of the same word or subword.
    local function joined(buf, a, b, sub)
        local class = buf:char_class(a, WORD)
        if class ~= buf:char_class(b, WORD) then return false end
        if not sub or class ~= 'word' then return true end
        if (buf:char(a) == '_') ~= (buf:char(b) == '_') then return false end
        return not Word.breaks(buf, a, b)
    end

    -- The start of the word after `pos`: out of the one it is in, then past the blanks.
    function Word.next_start(buf, pos, sub)
        local size = buf:len()
        local start = pos

        if pos < size and not is_blank(buf, pos, sub) then
            while buf:right(pos) < size and joined(buf, pos, buf:right(pos), sub) do
                pos = buf:right(pos)
            end
            pos = buf:right(pos)
        end

        while pos < size and is_blank(buf, pos, sub) do
            if pos ~= start and Word.empty_line(buf, pos) then return pos end
            pos = buf:right(pos)
        end

        return pos
    end

    -- The start of the word before `pos`: back past the blanks, then to where the word begins.
    function Word.prev_start(buf, pos, sub)
        if pos == 0 then return 0 end
        pos = buf:left(pos)

        while pos > 0 and is_blank(buf, pos, sub) and not Word.empty_line(buf, pos) do
            pos = buf:left(pos)
        end
        while pos > 0 and not is_blank(buf, pos, sub) and joined(buf, buf:left(pos), pos, sub) do
            pos = buf:left(pos)
        end

        return pos
    end

    -- The last char of the word `pos` is in.
    function Word.last(buf, pos, sub)
        while buf:right(pos) < buf:len() and joined(buf, pos, buf:right(pos), sub) do
            pos = buf:right(pos)
        end

        return pos
    end

    -- The end of the word after `pos`: past the blanks, then to the word's last char.
    function Word.next_end(buf, pos, sub)
        local size = buf:len()
        if pos >= size then return pos end
        pos = buf:right(pos)

        while pos < size and is_blank(buf, pos, sub) do
            pos = buf:right(pos)
        end
        while buf:right(pos) < size and not is_blank(buf, pos, sub) and joined(buf, pos, buf:right(pos), sub) do
            pos = buf:right(pos)
        end

        return pos
    end
end

---------------------------------------------------------------------------------------------------
-- The grammar. A motion takes a cursor somewhere, an object is a range around a cursor, an operator
-- waits for one of the two and changes what they cover, and an action changes the selections as
-- they are. The mode decides what a motion does: normal moves the cursor to it, visual extends the
-- selection to it, and after an operator it marks the text the operator takes.
--
-- What a motion marks for an operator is its `kind`: exclusive leaves the target out, inclusive
-- takes it, onto takes it going forward and is exclusive going back, as Vim's `f` and `F`, and
-- linewise takes every line between.

local motions = {}

-- `fn(buf, cursor, cx, i)` answers where cursor `i` goes, or nil to stay; a vertical motion also
-- answers the column it aims for, which the next vertical motion keeps. `ask(cx)` runs once
-- before, and answering false calls the motion off.
local function motion(name, doc_text, kind, fn, opts)
    opts = opts or {}
    motions[name] = {
        name = name,
        doc = doc_text,
        kind = kind,
        fn = fn,
        ask = opts.ask,
        jump = opts.jump,
        vertical = opts.vertical,
    }
end

-- `h` and `l` stay on their line. `l` reaches the line break, so `dl` takes the last char; a cursor
-- never stays there.
motion('left', 'Move left', 'exclusive', function(buf, c, cx)
    local start = buf:bol(buf:line_at(c))
    for _ = 1, cx.count do
        if c <= start then break end
        c = buf:left(c)
    end
    return c
end)

motion('right', 'Move right', 'exclusive', function(buf, c, cx)
    local stop = buf:eol(buf:line_at(c))
    for _ = 1, cx.count do
        if c >= stop then break end
        c = buf:right(c)
    end
    return c
end)

local function vertical(name, doc_text, dir, logical)
    motion(name, doc_text, 'linewise', function(buf, c, cx, i)
        local d = doc
        local goal = previous_goals and previous_goals[i]

        if not logical then return d.view:move(c, dir * cx.count, goal) end

        local col = goal or buf:col_of(c, d.tw)
        local n = math.max(math.min(buf:line_at(c) + dir * cx.count, buf:line_count() - 1), 0)

        return buf:byte_of(n, col, d.tw), col
    end, { vertical = true })
end

vertical('down', 'Move down', 1, false)
vertical('up', 'Move up', -1, false)
vertical('line_down', 'Move down a line', 1, true)
vertical('line_up', 'Move up a line', -1, true)

local function word_motion(name, doc_text, kind, step, sub)
    motion(name, doc_text, kind, function(buf, c, cx)
        for _ = 1, cx.count do
            c = step(buf, c, sub)
        end
        return c
    end)
end

word_motion('next_subword_start', 'Move to start of next subword', 'exclusive', Word.next_start, true)
word_motion('prev_subword_start', 'Move to start of previous subword', 'exclusive', Word.prev_start, true)
word_motion('next_subword_end', 'Move to end of next subword', 'inclusive', Word.next_end, true)
word_motion('next_word_start', 'Move to start of next word', 'exclusive', Word.next_start, false)
word_motion('prev_word_start', 'Move to start of previous word', 'exclusive', Word.prev_start, false)
word_motion('next_word_end', 'Move to end of next word', 'inclusive', Word.next_end, false)

-- What a word motion covers under an operator: the rest of the word under the cursor, which may
-- be its only char, and with a count the words after it.
for name, sub in pairs({ subword_rest = true, word_rest = false }) do
    motion(name, 'To the end of this ' .. (sub and 'subword' or 'word'), 'inclusive', function(buf, c, cx)
        c = Word.last(buf, c, sub)
        for _ = 2, cx.count do
            c = Word.next_end(buf, c, sub)
        end
        return c
    end)
end

motion('file_start', 'Goto line number <n> else file start', 'linewise', function(buf, _, cx)
    if not cx.has_count then return 0 end
    local n = math.min(cx.count, last_line(buf) + 1) - 1
    return buf:bol(n)
end, { jump = true })

motion('file_end', 'Goto last line', 'linewise', function(buf) return buf:bol(last_line(buf)) end, { jump = true })

motion('line_start', 'Goto line start', 'exclusive', function(buf, c) return buf:bol(buf:line_at(c)) end)

motion('first_nonblank', 'Goto first non-blank in line', 'exclusive', function(buf, c)
    local first = buf:first_non_ws(c)
    if first == buf:eol(buf:line_at(c)) then return c end
    return first
end)

motion('line_end', 'Goto line end', 'inclusive', function(buf, c)
    return math.max(buf:left(buf:eol(buf:line_at(c))), buf:bol(buf:line_at(c)))
end)

motion('column', 'Goto column', 'exclusive', function(buf, c, cx)
    local pos = buf:bol(buf:line_at(c))
    for _ = 2, cx.count do
        if pos >= buf:eol(buf:line_at(c)) then break end
        pos = buf:right(pos)
    end
    return pos
end)

local function window_row(where, cx)
    if where == 'top' then return margin() + cx.count - 1 end
    if where == 'center' then return screen.height // 2 end
    return screen.height - 1 - margin()
end

local function window_motion(name, doc_text, where)
    motion(name, doc_text, 'linewise', function(_, _, cx)
        local n, k = doc.view:from_top(window_row(where, cx))
        return doc.view:byte_at(n, k, 0)
    end)
end

window_motion('window_top', 'Goto window top', 'top')
window_motion('window_center', 'Goto window center', 'center')
window_motion('window_bottom', 'Goto window bottom', 'bottom')

motion('last_modification', 'Goto last modification', 'exclusive', function()
    return doc.history:last_edit()
end, { jump = true })

motion('matching_bracket', 'Goto matching bracket', 'inclusive', function(buf, c)
    return TextObject.matching(buf, c)
end, { jump = true })

-- The first match after `c`, or before it going backward, wrapping around the document.
function Search.next(found, c, backward)
    if #found == 0 then return nil end

    if backward then
        for i = #found, 1, -1 do
            if found[i].from < c then return found[i] end
        end
        notify('Wrapped around document')
        return found[#found]
    end

    for _, m in ipairs(found) do
        if m.from > c then return m end
    end
    notify('Wrapped around document')
    return found[1]
end

local function copy_ranges(rs)
    local out = {}
    for i, r in ipairs(rs) do
        out[i] = r
    end
    return out
end

-- The prompt shows where the primary cursor would land while the pattern is typed.
function Search.ask(backward)
    return function(cx)
        local buf = doc.buf
        local before, primary = ranges()
        local label = '/'
        if backward then label = '?' end

        local regex = prompt(label, {
            change = function(text)
                set(copy_ranges(before), primary)
                if text == '' then return end

                local m = Search.next(Search.matches(text), cursor(buf, before[primary]), backward)
                if not m then return end

                local shown = copy_ranges(before)
                shown[primary] = range(m.from, m.from)
                set(shown, primary)
            end,
            cancel = function() set(before, primary) end,
        })
        set(before, primary)

        if not regex or regex == '' then return false end

        registers['/'] = { regex }
        cx.found, cx.backward = Search.matches(regex), backward

        return true
    end
end

function Search.again(backward)
    return function(cx)
        local regex = (registers['/'] or {})[1]
        if not regex then
            fail('no search pattern')
            return false
        end

        cx.found, cx.backward = Search.matches(regex), backward

        return true
    end
end

-- Rust's regex::escape: every char the syntax gives a meaning to goes after a backslash.
function Search.escape(text) return (text:gsub('[%\\%.%+%*%?%(%)|%[%]{}%^%$#&%-~]', '\\%0')) end

-- What `*` searches: in visual mode the primary selection as it is, otherwise the word under the
-- cursor between word boundaries.
function Search.pattern()
    local buf = doc.buf
    local r = doc.sel.ranges[doc.sel.primary]
    if mode == 'visual' then return Search.escape(fragment(r)) end

    local c = cursor(buf, r)
    if buf:char_class(c, WORD) ~= 'word' then return nil end

    local s, e = TextObject.word(buf, c, true)
    return '\\b' .. buf:slice(s, e) .. '\\b'
end

function Search.star(cx)
    local regex = Search.pattern()
    if not regex then
        fail('no word under cursor')
        return false
    end

    registers['/'] = { regex }
    cx.found, cx.backward = Search.matches(regex), false

    return true
end

function Search.target(_, c, cx)
    local m = Search.next(cx.found, c, cx.backward)
    return m and m.from
end

function Search.motion(name, doc_text, ask)
    motion(name, doc_text, 'exclusive', Search.target, { ask = ask, jump = true })
end

Search.motion('search', 'Search for regex pattern', Search.ask(false))
Search.motion('rsearch', 'Reverse search for regex pattern', Search.ask(true))
Search.motion('search_next', 'Goto next search match', Search.again(false))
Search.motion('search_prev', 'Goto previous search match', Search.again(true))
Search.motion('search_selection', 'Search for the word or the selection', Search.star)

---------------------------------------------------------------------------------------------------
-- Actions. Each gets a context with the count typed before it.

local commands = {}

local function command(name, doc_text, fn)
    commands[name] = { name = name, doc = doc_text, fn = fn }
end

command('goto_next_buffer', 'Goto next buffer', function(cx)
    for i, d in ipairs(docs) do
        if d == doc then return focus(docs[(i - 1 + cx.count) % #docs + 1]) end
    end
end)
command('goto_previous_buffer', 'Goto previous buffer', function(cx)
    for i, d in ipairs(docs) do
        if d == doc then return focus(docs[(i - 1 - cx.count) % #docs + 1]) end
    end
end)
command('goto_last_accessed_file', 'Goto last accessed file', function()
    for _, d in ipairs(docs) do
        if d.previous then return focus(d) end
    end
    fail('no last accessed buffer')
end)
command('goto_last_modified_file', 'Goto last modified file', function()
    local best
    for _, d in ipairs(docs) do
        if d ~= doc and d.modification and (not best or d.modification > best.modification) then best = d end
    end
    if not best then return fail('no last modified buffer') end
    focus(best)
end)

---------------------------------------------------------------------------------------------------
-- Modes

local function enter_insert() mode = 'insert' end

-- A cursor sits on a char of its line, never on the line break unless the line is empty, as in Vim.
local function on_text(buf, pos)
    if buf:char_class(pos) == 'eol' and pos > buf:bol(buf:line_at(pos)) then return buf:left(pos) end
    return pos
end

-- Each selection down to its cursor, a grapheme wide, which is all normal mode keeps.
local function collapse()
    local buf = doc.buf
    each(function(r)
        local c = on_text(buf, cursor(buf, r))
        return range(c, c)
    end)
end

local function leave_insert()
    local buf = doc.buf

    if doc.indented then
        local changes = {}
        for _, r in ipairs(doc.sel.ranges) do
            local n = buf:line_at(cursor(buf, r))
            if buf:line(n):match('^[ \t]+$') then table.insert(changes, { buf:bol(n), buf:eol(n), '' }) end
        end
        edit(changes)
    end

    -- Each cursor steps back onto the char before it, unless it is at the start of its line.
    each(function(r)
        local c = cursor(buf, r)
        if c > buf:bol(buf:line_at(c)) then c = buf:left(c) end
        return range(c, c)
    end)

    doc.indented = false
    commit()
end

-- One level back: insert and visual go to normal, and normal with several cursors keeps the primary.
command('normal_mode', 'Back to normal mode', function()
    if mode == 'insert' then
        leave_insert()
    elseif mode == 'normal' then
        local rs, primary = ranges()
        set({ rs[primary] }, 1)
    end
    mode = 'normal'
end)

command('visual_mode', 'Toggle visual mode', function()
    if mode == 'visual' and not visual_line then
        mode = 'normal'
    else
        mode, visual_line = 'visual', false
    end
end)

command('visual_line_mode', 'Toggle visual line mode', function()
    if mode == 'visual' and visual_line then
        mode = 'normal'
    else
        mode, visual_line = 'visual', true
    end
end)

command('insert_mode', 'Insert before selection', function()
    enter_insert()
    each(function(r) return range(to(r), from(r)) end)
end)
-- After the selection's last char; a cursor on an empty line has none, and inserts on that line.
command('append_mode', 'Append after selection', function()
    enter_insert()
    local buf = doc.buf
    local rs = doc.sel.ranges
    local last = rs[#rs]
    if last.anchor ~= last.head and to(last) == buf:len() then
        local primary = doc.sel.primary
        edit({ { buf:len(), buf:len(), doc.newline } })
        set(rs, primary)
    end
    each(function(r)
        if Word.empty_line(buf, from(r)) then return range(from(r), from(r)) end
        return range(from(r), buf:right(to(r)))
    end)
end)

local function insert_with_indent(at_end)
    return function()
        enter_insert()
        local buf = doc.buf
        each(function(r)
            local n = buf:line_at(cursor(buf, r))
            local pos = at_end and buf:eol(n) or buf:first_non_ws(buf:bol(n))
            return range(pos, pos)
        end)
    end
end
command('insert_at_line_start', 'Insert at start of line', insert_with_indent(false))
command('insert_at_line_end', 'Insert at end of line', insert_with_indent(true))

-- Helix's comment::get_comment_token: the line comment token when line `n` starts with it, which the
-- next line continues, as continue-comments does by default.
local function comment_token(buf, n)
    local token = doc.comment
    local first = buf:first_non_ws(buf:bol(n))
    if token and buf:slice(first, first + #token) == token then return token end
end

local function open_line(below)
    return function(cx)
        enter_insert()
        local buf = doc.buf
        local rs, primary = ranges()
        local changes, spots = {}, {}
        for i, r in ipairs(rs) do
            local n = below and buf:line_at(buf:left(to(r))) or buf:line_at(from(r))
            if below and to(r) == from(r) then n = buf:line_at(to(r)) end
            local token = comment_token(buf, n)
            local indent = token and buf:line(n):match('^[ \t]*') or indent_like(doc, buf:line(n))
            local lead = indent .. (token and token .. ' ' or '')
            local text, pos
            if below then
                pos = buf:eol(n)
                text = string.rep(doc.newline .. lead, cx.count)
            else
                pos = buf:bol(n)
                text = string.rep(lead .. doc.newline, cx.count)
            end
            changes[i] = { pos, pos, text }
            spots[i] = { below = below, indent = #lead }
        end
        local spans = edit(changes)
        local out = {}
        for i, s in ipairs(spans) do
            local step_len = #doc.newline + spots[i].indent
            for j = 1, cx.count do
                local p
                if below then
                    p = s[1] + j * step_len
                else
                    p = s[1] + (j - 1) * step_len + spots[i].indent
                end
                table.insert(out, range(p, p))
            end
        end
        doc.indented = true
        set(out, math.min(primary, #out))
    end
end
command('open_below', 'Open new line below selection', open_line(true))
command('open_above', 'Open new line above selection', open_line(false))

---------------------------------------------------------------------------------------------------
-- Changing text

local function yank_to(name)
    local values = fragments()
    write_register(name, values)
    notify(string.format('yanked %d selection%s', #values, #values == 1 and '' or 's'))
end

local function linewise()
    local buf = doc.buf
    for _, r in ipairs(doc.sel.ranges) do
        local first, last = lines_of(buf, r)
        if from(r) ~= buf:bol(first) or to(r) ~= line_start(buf, last + 1) then return false end
    end
    return true
end

-- Deleting copies what goes, and changing whole lines leaves an empty one to type in.
local function delete(change)
    write_register('"', fragments())
    local whole = linewise()
    local changes = {}
    for i, r in ipairs(doc.sel.ranges) do
        changes[i] = { from(r), to(r), '' }
    end
    edit(changes)
    if not change then
        mode = 'normal'
    elseif whole then
        commands.open_above.fn({ count = 1 })
    else
        enter_insert()
    end
end

-- In normal mode `x` and `~` take the char under each cursor and as many after it as the count
-- says, never past the line, as Vim's `dl`; on an empty line there is nothing to take. Answers
-- whether anything is left to act on.
local function chars_ahead(cx)
    if mode ~= 'normal' then return true end
    local buf = doc.buf
    local rs, primary = ranges()
    local out = {}
    for _, r in ipairs(rs) do
        local c = cursor(buf, r)
        local e = motions.right.fn(buf, c, cx)
        if e > c then table.insert(out, range(c, e)) end
    end
    if #out == 0 then return false end
    set(out, math.min(primary, #out))
    return true
end

command('delete_selection', 'Delete selection', function(cx)
    if chars_ahead(cx) then delete(false) end
end)

local function paste(cx, before, values)
    if #values == 0 then return end
    local buf = doc.buf
    local lines = false
    for _, v in ipairs(values) do
        if v:sub(-1) == '\n' then lines = true end
    end
    local rs, primary = ranges()
    local changes = {}
    for i, r in ipairs(rs) do
        local value = (values[i] or values[#values]):rep(cx.count)
        local pos
        if before then
            pos = lines and buf:bol(buf:line_at(from(r))) or from(r)
        elseif lines then
            local _, last = lines_of(buf, r)
            pos = line_start(buf, last + 1)
        else
            pos = to(r)
        end
        changes[i] = { pos, pos, value }
    end
    local spans = edit(changes)
    for i, s in ipairs(spans) do
        rs[i] = range(s[1], s[2])
    end
    set(rs, primary)
    if doc.dir then Oil.pasted(values, spans) end
end

command('paste_after', 'Paste after selection', function(cx) paste(cx, false, read_register('"')) end)
command('paste_before', 'Paste before selection', function(cx) paste(cx, true, read_register('"')) end)
command('yank_to_clipboard', 'Yank selections to clipboard', function() yank_to('*') end)
command('paste_clipboard_after', 'Paste clipboard after selection', function(cx) paste(cx, false, read_register('*')) end)
command('paste_clipboard_before', 'Paste clipboard before selection', function(cx) paste(cx, true, read_register('*')) end)

command('replace_with_yanked', 'Replace selections with yanked text', function(cx)
    local values = read_register('"')
    if #values == 0 then return end
    replace_each(function(_, i) return (values[i] or values[#values]):rep(cx.count) end)
end)

-- In normal mode the cursor ends after what it toggled, as Vim's `~`.
command('switch_case', 'Switch (toggle) case', function(cx)
    if not chars_ahead(cx) then return end
    local toggling = mode == 'normal'
    replace_each(function(r)
        return (
            fragment(r):gsub('%a', function(c)
                local up = c:upper()
                return up == c and c:lower() or up
            end)
        )
    end)
    if toggling then each(function(r) return range(to(r), to(r)) end) end
end)

-- The lines the selections touch, and with `count` that many lines from the first of each.
local function touched_lines(count)
    local buf, seen, list = doc.buf, {}, {}
    for _, r in ipairs(doc.sel.ranges) do
        local first, last = lines_of(buf, r)
        last = math.min(math.max(last, first + (count or 1) - 1), last_line(buf))
        for n = first, last do
            if not seen[n] then
                seen[n] = true
                table.insert(list, n)
            end
        end
    end
    table.sort(list)
    return list
end

command('indent', 'Indent selection', function(cx)
    local buf, changes = doc.buf, {}
    for _, n in ipairs(touched_lines()) do
        if buf:line(n) ~= '' then
            local bol = buf:bol(n)
            table.insert(changes, { bol, bol, doc.unit:rep(cx.count) })
        end
    end
    edit(changes)
end)
command('unindent', 'Unindent selection', function(cx)
    local buf, changes = doc.buf, {}
    local w = doc.unit == '\t' and doc.tw or #doc.unit
    for _, n in ipairs(touched_lines()) do
        local line, bol = buf:line(n), buf:bol(n)
        local cut, cols = 0, 0
        while cut < #line and cols < w * cx.count do
            local c = line:sub(cut + 1, cut + 1)
            if c == '\t' then
                cols = cols + w
            elseif c == ' ' then
                cols = cols + 1
            else
                break
            end
            cut = cut + 1
        end
        if cut > 0 then table.insert(changes, { bol, bol + cut, '' }) end
    end
    edit(changes)
end)

command('join_selections', 'Join lines inside selection', function()
    local buf = doc.buf
    local changes, seen = {}, {}
    for _, r in ipairs(doc.sel.ranges) do
        local first, last = lines_of(buf, r)
        if first == last then last = last + 1 end
        for n = first, math.min(last, buf:line_count() - 1) - 1 do
            if not seen[n] then
                seen[n] = true
                local eol = buf:eol(n)
                local next_start = line_start(buf, n + 1)
                local next_text = buf:first_non_ws(next_start)
                local sep = (next_text == buf:eol(n + 1) or buf:line(n) == '') and '' or ' '
                local trimmed = eol - #(buf:line(n):match('[ \t]*$'))
                table.insert(changes, { trimmed, next_text, sep })
            end
        end
    end
    edit(changes)
end)

-- Each selection, without the blanks around it, goes between the language's first block comment
-- tokens, or comes out of the ones it is between.
command('toggle_block_comments', 'Block comment/uncomment selections', function()
    local tokens = doc.language and doc.language['block-comment-tokens'] or {}
    if tokens.start then tokens = { tokens } end
    if #tokens == 0 then return fail('no block comment tokens for this file') end

    local buf, changes = doc.buf, {}
    for _, r in ipairs(doc.sel.ranges) do
        local text = buf:slice(from(r), to(r))
        local s, e = from(r) + #text:match('^%s*'), to(r) - #text:match('%s*$')
        if s < e then
            local inner = buf:slice(s, e)
            local found
            for _, t in ipairs(tokens) do
                local fits = #inner >= #t.start + #t['end']
                local around = inner:sub(1, #t.start) == t.start and inner:sub(-#t['end']) == t['end']
                if fits and around and (not found or #t.start > #found.start) then found = t end
            end

            if found then
                local a, b = #found.start, #found['end']
                if inner:sub(a + 1, a + 1) == ' ' then a = a + 1 end
                if #inner - b - 1 >= a and inner:sub(-b - 1, -b - 1) == ' ' then b = b + 1 end
                table.insert(changes, { s, s + a, '' })
                table.insert(changes, { e - b, e, '' })
            else
                table.insert(changes, { s, s, tokens[1].start .. ' ' })
                table.insert(changes, { e, e, ' ' .. tokens[1]['end'] })
            end
        end
    end
    edit(changes)
end)

-- Line comments where the language has a token for them, block comments where it only has those.
command('toggle_comments', 'Comment/uncomment selections', function(cx)
    local token = doc.comment
    if not token and doc.language and doc.language['block-comment-tokens'] then
        return commands.toggle_block_comments.fn(cx)
    end
    if not token then return fail('no comment tokens for this file') end
    local buf, lines = doc.buf, touched_lines(cx.count)
    local commented, indent = true, math.huge
    for _, n in ipairs(lines) do
        local ws, rest = buf:line(n):match('^([ \t]*)(.*)$')
        if rest ~= '' then
            indent = math.min(indent, #ws)
            if rest:sub(1, #token) ~= token then commented = false end
        end
    end
    if indent == math.huge then return end
    local changes = {}
    for _, n in ipairs(lines) do
        local line, bol = buf:line(n), buf:bol(n)
        local ws, rest = line:match('^([ \t]*)(.*)$')
        if rest ~= '' then
            if commented then
                local cut = #token
                if rest:sub(cut + 1, cut + 1) == ' ' then cut = cut + 1 end
                table.insert(changes, { bol + #ws, bol + #ws + cut, '' })
            else
                table.insert(changes, { bol + indent, bol + indent, token .. ' ' })
            end
        end
    end
    edit(changes)
end)

---------------------------------------------------------------------------------------------------
-- Selections

command('select_all', 'Select whole document', function()
    set({ range(0, doc.buf:len()) }, 1)
    mode = 'visual'
end)

command('flip_selections', 'Flip selection cursor and anchor', function()
    each(function(r) return range(r.head, r.anchor) end)
end)

-- The n-th range of every line lines up with the n-th of the others, by padding before it.
command('align_selections', 'Align selections in column', function()
    local d, buf = doc, doc.buf
    local columns, line, n = {}, nil, 0
    for _, r in ipairs(doc.sel.ranges) do
        local first, last = lines_of(buf, r)
        if first ~= last then return fail('align cannot work with multi line selections') end
        if first ~= line then
            line, n = first, 0
        end
        n = n + 1
        columns[n] = columns[n] or {}
        table.insert(columns[n], r)
    end
    local changes = {}
    local shift = {}
    for _, column in ipairs(columns) do
        local widest = 0
        for _, r in ipairs(column) do
            local l = buf:line_at(from(r))
            widest = math.max(widest, buf:col_of(from(r), d.tw) + (shift[l] or 0))
        end
        for _, r in ipairs(column) do
            local l = buf:line_at(from(r))
            local col = buf:col_of(from(r), d.tw) + (shift[l] or 0)
            if col < widest then
                table.insert(changes, { from(r), from(r), string.rep(' ', widest - col) })
                shift[l] = (shift[l] or 0) + widest - col
            end
        end
    end
    edit(changes)
end)

-- A selection for every match of the regex inside the selections, shown while it is typed.
command('select_regex', 'Select all regex matches inside selections', function()
    local before, primary = ranges()

    local function apply(regex)
        local out = {}
        for _, r in ipairs(before) do
            for _, m in ipairs(Search.matches(regex, from(r), to(r))) do
                table.insert(out, range(m.from, m.to))
            end
        end
        return out
    end

    local regex = prompt('select:', {
        change = function(text)
            local out = apply(text)
            if #out > 0 then
                set(out, 1)
            else
                set(copy_ranges(before), primary)
            end
        end,
        cancel = function() set(before, primary) end,
    })
    if not regex then return end

    set(copy_ranges(before), primary)
    jumplist.push()

    local out = apply(regex)
    if #out == 0 then
        set(before, primary)
        return fail('nothing selected')
    end
    set(out, 1)
end)

-- Whether a selection already covers part of the match.
local function taken(rs, m)
    for _, r in ipairs(rs) do
        if from(r) < m.to and m.from < to(r) then return true end
    end
    return false
end

-- A cursor, or in visual mode a selection, on the next match of the search pattern after the
-- primary, as `n` finds it; with no pattern yet, `*`'s. The new one becomes the primary, so a count
-- keeps going, and a match that already has one stops it.
command('add_next_match', 'Add a selection on the next match', function(cx)
    local regex = (registers['/'] or {})[1]
    if not regex then
        regex = Search.pattern()
        if not regex then return fail('no search pattern') end
        registers['/'] = { regex }
    end

    local found = Search.matches(regex)
    for _ = 1, cx.count do
        local rs = ranges()
        local m = Search.next(found, primary_cursor(), false)
        if not m or taken(rs, m) then return end

        if mode == 'visual' then
            table.insert(rs, range(m.from, m.to))
        else
            table.insert(rs, range(m.from, m.from))
        end
        set(rs, #rs)
    end
end)

-- A cursor on the primary's column of the next line that has a char there, so the cursors line up,
-- and none past the last line. The new one becomes the primary, so a count keeps going.
command('add_cursor_below', 'Add a cursor below', function(cx)
    local buf, tw = doc.buf, doc.tw
    for _ = 1, cx.count do
        local c = primary_cursor()
        local col = buf:col_of(c, tw)
        local n = buf:line_at(c) + 1
        local pos

        while not pos and n <= last_line(buf) do
            local p = buf:byte_of(n, col, tw)
            local lands = buf:col_of(p, tw) == col and (p < buf:eol(n) or col == 0)
            if lands then pos = p end
            n = n + 1
        end

        if not pos then return end

        local rs = ranges()
        table.insert(rs, range(pos, pos))
        set(rs, #rs)
    end
end)

---------------------------------------------------------------------------------------------------
-- Surround, as nvim-surround's defaults: an opening bracket puts a space inside each side and a
-- closing one doesn't, a quote or any other char goes on both sides. Pairs are named as objects
-- name them (`TextObject.pair`).

local Surround = {}
do
    local SPACED = { ['('] = true, ['{'] = true, ['<'] = true, ['['] = true }

    function Surround.delimiters(ch)
        local opener, closer = TextObject.pair_of(ch)
        if SPACED[ch] then return opener .. ' ', ' ' .. closer end
        return opener, closer
    end

    -- The pair `ch` names around `pos`, as where its opener starts and ends and where its closer
    -- starts and ends. An opening bracket takes a space inside each side too, as nvim-surround
    -- deletes it.
    local function find(buf, pos, ch)
        local l, r, opener, closer = TextObject.pair(buf, pos, ch)
        if not l then return nil end

        local open_end, close_start = l + #opener, r

        if SPACED[ch] then
            if buf:char(open_end) == ' ' then open_end = open_end + 1 end
            if close_start > open_end and buf:char(buf:left(close_start)) == ' ' then close_start = close_start - 1 end
        end

        return l, open_end, close_start, r + #closer
    end

    -- The pair around every cursor, each once, replaced with the opener and closer `make()` gives.
    function Surround.edit(ch, make)
        local buf = doc.buf
        local changes, seen = {}, {}

        for _, r in ipairs(doc.sel.ranges) do
            local open_from, open_to, close_from, close_to = find(buf, cursor(buf, r), ch)
            if not open_from then return fail('no surrounding pair') end

            if not seen[open_from] then
                seen[open_from] = true
                local opener, closer = make()
                table.insert(changes, { open_from, open_to, opener })
                table.insert(changes, { close_from, close_to, closer })
            end
        end

        edit(changes)
    end
end

command('surround_delete', 'Delete the surrounding pair', function()
    local ch = next_char()
    if not ch then return end
    Surround.edit(ch, function() return '', '' end)
end)

command('surround_change', 'Change the surrounding pair', function()
    local old = next_char()
    if not old then return end
    local new = next_char()
    if not new then return end
    Surround.edit(old, function() return Surround.delimiters(new) end)
end)

---------------------------------------------------------------------------------------------------
-- Leap, as leap.nvim's defaults with `ignorecase` and `smartcase`, as the old ~/.config/nvim had
-- them. The first char finds every pair on screen that starts with it, nearest first, and the pairs
-- that touch a delimiter or the edge of their line already show the label they will take. The
-- second char picks the pairs and, when the rest fit in the safe labels, the cursor jumps to the
-- nearest at once and a key that is no label goes on as a key; otherwise every pair gets a label,
-- in groups that `space` and `backspace` step through, and nothing moves until one is typed. Under
-- an operator nothing can move before the choice, so every pair gets a label, the nearest the
-- first. Enter as the second char takes the nearest pair whatever its second char, and as the
-- first it repeats the last search.
--
-- A label covers the first char of its pair. Case is smart on the first char and ignored on the
-- second, the chars of each of leap's equivalence classes match each other, a run of the same char
-- gives one pair at its start, and a line break pairs with itself, so a blank typed twice reaches
-- the end of a line.
--
-- It is a motion every cursor follows to the same target: in normal mode the cursors meet there and
-- become one, in visual mode each selection stretches to it, and an operator takes the target too
-- going forward, as leap's `inclusive`.

local Leap = {}
do
    local SAFE_LABELS = 'fsnut/FSNLHMUGTZ?'
    local LABELS = 'fsnjklhodweimbuyvrgtaqpcxz/FSNJKLHODWEIMBUYVRGTAQPCXZ?'
    local CLASSES = { ' \t\r\n', '([{', ')]}', '\'"`' }
    local NEWLINE = '\n'
    local CONCEALED = '·'
    -- LeapLabel and LeapMatch in the old ~/.config/nvim; leap dims the label of the next group.
    local LABEL = { fg = '#ECD8AE', bold = true }
    local DIMMED = { fg = '#ECD8AE', bold = true, dim = true }
    local MATCH = { fg = '#B7C8CB', bold = true }

    local last

    local function key_of(ch, exact)
        for _, class in ipairs(CLASSES) do
            if class:find(ch, 1, true) then return class end
        end

        if exact then return ch end

        return ch:lower()
    end

    local function char_at(buf, pos)
        if pos == buf:eol(buf:line_at(pos)) then return NEWLINE end

        return buf:slice(pos, buf:right(pos))
    end

    local function pair_at(buf, pos)
        local first = char_at(buf, pos)
        if first == NEWLINE then return first, first end

        return first, char_at(buf, buf:right(pos))
    end

    local function char_before(buf, pos)
        if pos == buf:bol(buf:line_at(pos)) then return NEWLINE end

        return char_at(buf, buf:left(pos))
    end

    local function is_delimiter(ch)
        return ch == NEWLINE or ch:find('^[\1-\64\91-\96\123-\127]$') ~= nil
    end

    -- leap's default preview: no pair that starts with a blank, and the rest when they touch a
    -- delimiter or the edge of their line, or are a delimiter between letters.
    local function previewable(buf, pos, first, second)
        if first ~= NEWLINE and first:find('^%s$') then return false end

        return is_delimiter(char_before(buf, pos)) or is_delimiter(first) or is_delimiter(second)
    end

    -- leap's rank: the distance on screen, columns counted at 0.3 of a row, and the cursor's line
    -- first, ahead of the cursor before behind it.
    local function rank(rows, cols, ahead)
        local distance = math.sqrt((cols * 0.3) ^ 2 + rows ^ 2)
        if rows ~= 0 then return distance end
        if ahead then return distance - 1998 end

        return distance - 999
    end

    -- Every pair on screen that starts with `first`, nearest to `c` first.
    local function targets(d, c, first)
        local buf = d.buf
        local exact = first:find('%u') ~= nil
        local want = key_of(first, exact)

        local start = buf:bol((d.view:top()))
        local stop = line_start(buf, d.view:from_top(screen.height - 1) + 1)
        local line, col = buf:line_at(c), buf:col_of(c, d.tw)
        local found = {}

        local pos = start
        while pos < stop do
            local a, b = pair_at(buf, pos)
            local at_bol = pos == buf:bol(buf:line_at(pos))
            local starts_run = a == NEWLINE or at_bol or key_of(char_before(buf, pos), exact) ~= want
            local is_pair = key_of(a, exact) == want and (key_of(b, exact) ~= want or starts_run)

            if is_pair and pos ~= c then
                local rows = math.abs(buf:line_at(pos) - line)
                local cols = math.abs(buf:col_of(pos, d.tw) - col)
                table.insert(found, {
                    pos = pos,
                    first = a,
                    second = b,
                    key = key_of(b, false),
                    preview = previewable(buf, pos, a, b),
                    rank = rank(rows, cols, pos > c),
                })
            end
            pos = buf:right(pos)
        end

        table.sort(found, function(x, y) return x.rank < y.rank end)

        return found
    end

    -- The pairs whose second char is `key`, in the order they came.
    local function with_key(found, key)
        local list = {}
        for _, t in ipairs(found) do
            if t.key == key then table.insert(list, t) end
        end

        return list
    end

    -- leap's labels for the pairs of one second char: when the rest fit in the safe labels the
    -- nearest takes none, as the cursor jumps to it, and otherwise the labels go round in groups.
    -- Answers whether the cursor jumps and how many groups there are.
    local function label(list, operator)
        local auto = not (operator and #list > 1) and #list - 1 <= #SAFE_LABELS
        local alphabet = LABELS
        if auto then alphabet = SAFE_LABELS end

        local groups = 0
        for i, t in ipairs(list) do
            local n = i
            if auto then n = i - 1 end

            t.label, t.group = nil, nil
            if n >= 1 then
                local k = (n - 1) % #alphabet + 1
                t.label = alphabet:sub(k, k)
                t.group = (n - 1) // #alphabet + 1
                groups = t.group
            end
        end

        return auto, groups
    end

    -- The label `t` shows while `group` is active: its own in the active group, a dot in the next,
    -- and with `preview` a dot in every group after.
    local function shown_label(t, group, preview)
        local relative = t.group - group
        if relative == 1 then return t.label, LABEL end
        if relative == 2 or (preview and relative > 2) then return CONCEALED, DIMMED end

        return nil
    end

    local function mark(list, pos, text, style)
        table.insert(list, { pos = pos, text = text, typed = '', style = style })
    end

    -- What the labels show after the second char.
    local function chosen(list, group)
        local marks = {}
        for _, t in ipairs(list) do
            if t.label then
                local text, style = shown_label(t, group, false)
                if text then mark(marks, t.pos, text, style) end
            end
        end

        return marks
    end

    -- What the labels show after the first char: each second char's pairs labeled on their own,
    -- the pair the cursor would jump to lit as a match. A label on the second char of a lit pair
    -- turns into a dot and the pair goes dark, so neither reads as the other.
    local function preview(d, found, operator)
        local buf = d.buf
        local keys, lists = {}, {}
        for _, t in ipairs(found) do
            if not lists[t.key] then
                lists[t.key] = {}
                table.insert(keys, t.key)
            end
            table.insert(lists[t.key], t)
        end

        for _, key in ipairs(keys) do
            label(lists[key], operator)
        end

        local lit_before = {}
        for _, t in ipairs(found) do
            if t.preview and not t.label then lit_before[buf:right(t.pos)] = t end
        end

        local dark = {}
        local marks = {}
        for _, t in ipairs(found) do
            if t.preview and t.label then
                local text, style = shown_label(t, 0, true)
                if text and lit_before[t.pos] then
                    dark[lit_before[t.pos]] = true
                    text = CONCEALED
                end
                if text then mark(marks, t.pos, text, style) end
            end
        end

        for _, t in ipairs(found) do
            if t.preview and not t.label and not dark[t] then
                if t.first == NEWLINE then
                    mark(marks, t.pos, ' ', MATCH)
                else
                    mark(marks, t.pos, t.first, MATCH)
                end
                if not t.second:find('^%s$') and t.second ~= NEWLINE then
                    mark(marks, buf:right(t.pos), t.second, MATCH)
                end
            end
        end

        return marks
    end

    -- The primary cursor shown on `pos` while the labels wait, as the motion will leave it.
    local function show_at(pos)
        local rs, primary = ranges()
        rs[primary] = put_cursor(doc.buf, rs[primary], pos, mode == 'visual')
        set(rs, primary)
    end

    -- Waits for a label among `list`'s pairs and answers the position it picks, or nil. A key that
    -- picks none goes back on the queue for whatever reads keys next.
    local function choose(list, auto, groups)
        if auto then show_at(list[1].pos) end

        local group = 0
        local stepped = false
        local key, name
        while true do
            labels = chosen(list, group)
            key = next_key()
            labels = nil
            name = keymap.name(key)

            local step = 0
            if name == 'space' then step = 1 end
            if name == 'backspace' and stepped then step = -1 end
            if step == 0 or groups < 2 then break end

            group = math.max(0, math.min(group + step, groups - 1))
            stepped = true
        end

        if name == 'C-c' or name == 'esc' then
            if auto then return list[1].pos end
            return nil
        end

        if name == 'ret' and not auto and group == 0 then return list[1].pos end

        if key.ch and not key.ctrl and not key.alt then
            for _, t in ipairs(list) do
                if t.label == key.ch and t.group == group + 1 then return t.pos end
            end
        end

        table.insert(queue, 1, key)
        if auto then return list[1].pos end

        return nil
    end

    -- The motion's `ask`: reads the pair, and a label when it needs one, and leaves the target in
    -- `cx.target`. The pairs are found around the primary cursor.
    function Leap.ask(cx)
        pending = { keys = 'f' }
        local key = next_key()
        pending = nil

        local repeating = key.code == 'enter'
        local first, second
        if repeating then
            if not last then
                notify('no previous search')
                return false
            end
            first, second = last.first, last.second
        else
            first = char_of(key)
            if not first then return false end
        end

        local d = doc
        local before, primary = ranges()
        local found = targets(d, cursor(d.buf, before[primary]), first)

        if #found == 0 then
            notify('not found: ' .. first)
            return false
        end

        if not repeating then
            labels = preview(d, found, cx.operator)
            pending = { keys = 'f' .. first }
            local key2 = next_key()
            labels, pending = nil, nil

            if key2.code ~= 'enter' then
                second = char_of(key2)
                if not second then return false end
            end
        end

        last = { first = first, second = second }

        local n = 1
        if cx.has_count then n = cx.count end

        if not second then
            if not found[n] then return false end
            cx.target = found[n].pos
            return true
        end

        local list = with_key(found, key_of(second, false))
        if #list == 0 then
            notify('not found: ' .. first .. second)
            return false
        end

        if cx.has_count then
            if not list[n] then return false end
            cx.target = list[n].pos
            return true
        end

        if #list == 1 then
            cx.target = list[1].pos
            return true
        end

        local auto, groups = label(list, cx.operator)
        local pos = choose(list, auto, groups)
        set(before, primary)
        if not pos then return false end

        cx.target = pos
        return true
    end
end

motion('leap', 'Jump to a pair of chars on screen', 'onto', function(_, _, cx) return cx.target end, {
    ask = Leap.ask,
    jump = true,
})

---------------------------------------------------------------------------------------------------
-- History, macros, jumps

command('undo', 'Undo change', function(cx) undo(cx.count) end)
command('redo', 'Redo change', function(cx) redo(cx.count) end)

-- One macro, as Helix's default register: Q records and stops, q replays it.
command('record_macro', 'Record macro', function()
    if recording then
        local keys = recording.keys
        table.remove(keys)
        macro = keys
        notify('Recorded macro')
        recording = nil
    else
        recording = { keys = {} }
        notify('Recording macro')
    end
end)

-- Its end frees the macro once the keys before it have run, so a macro that replays itself is
-- refused instead of queueing its keys forever.
command('replay_macro', 'Replay macro', function(cx)
    if replaying then return fail('Cannot replay the macro while it is replaying') end
    if not macro then return fail('No macro recorded') end
    local list = {}
    for _ = 1, cx.count do
        for _, k in ipairs(macro) do
            table.insert(list, k)
        end
    end
    table.insert(list, { kind = 'replayed' })
    replaying = true
    for i = #list, 1, -1 do
        table.insert(queue, 1, list[i])
    end
end)

local function jump(dir)
    return function(cx)
        local j = jumplist.step(dir, cx.count)
        if not j then return end
        if j.doc ~= doc then focus(j.doc) end
        set(jumplist.ranges(j), j.primary)
        -- ensure_cursor_in_view_center: a jump off the screen lands in its middle.
        local dist = doc.view:rows_from_top(doc.view:visual(primary_cursor()))
        if not dist or dist < 0 or dist >= screen.height then align('center') end
    end
end
command('jump_backward', 'Jump backward on jumplist', jump(-1))
command('jump_forward', 'Jump forward on jumplist', jump(1))

---------------------------------------------------------------------------------------------------
-- View

local function scroll(rows_by, sync)
    local d = doc
    d.view:set_top(d.view:from_top(rows_by))
    local buf = d.buf
    local rs, primary = ranges()
    local r = rs[primary]
    local n, k, col = d.view:visual(cursor(buf, r))
    local off = margin()
    local target
    if sync then
        n, k = d.view:step(n, k, rows_by)
        target = d.view:byte_at(n, k, col)
    else
        local dist = d.view:rows_from_top(n, k)
        if not dist or dist < off then
            local tn, tk = d.view:from_top(off)
            target = d.view:byte_at(tn, tk, col)
        elseif dist > screen.height - 1 - off then
            local tn, tk = d.view:from_top(screen.height - 1 - off)
            target = d.view:byte_at(tn, tk, col)
        end
    end
    if target then
        rs[primary] = put_cursor(buf, r, target, mode == 'visual')
        set(rs, primary)
    end
end

command(
    'page_cursor_half_up',
    'Move page and cursor half up',
    function(cx) scroll(-(screen.height // 2) * cx.count, true) end
)
command(
    'page_cursor_half_down',
    'Move page and cursor half down',
    function(cx) scroll((screen.height // 2) * cx.count, true) end
)
command('align_view_center', 'Align view center', function() align('center') end)
command('align_view_top', 'Align view top', function() align('top') end)
command('align_view_bottom', 'Align view bottom', function() align('bottom') end)

---------------------------------------------------------------------------------------------------
-- Insert mode

-- `make(cursor)` gives the text to insert there and how many of its bytes go before the cursor.
local function insert_text(make)
    local buf = doc.buf
    local rs = ranges()
    local changes, back = {}, {}
    for i, r in ipairs(rs) do
        local c = cursor(buf, r)
        local text, before = make(c)
        changes[i] = { c, c, text }
        back[i] = #text - (before or #text)
    end
    local width_one = {}
    for i, r in ipairs(rs) do
        width_one[i] = buf:right(from(r)) >= to(r)
    end
    edit(changes)
    local out, p = ranges()
    for i, r in ipairs(out) do
        if back[i] and back[i] > 0 then
            local c = cursor(buf, r) - back[i]
            if width_one[i] then
                out[i] = r.head >= r.anchor and range(c, buf:right(c)) or range(buf:right(c), c)
            else
                out[i] = range(r.anchor, r.head - back[i])
            end
        end
    end
    set(out, p)
end

local function insert_char(ch)
    local buf = doc.buf
    local close_of_open = (doc.pairs or languages.auto_pairs)[ch]
    local is_close = false
    for opener, closer in pairs((doc.pairs or languages.auto_pairs)) do
        if closer == ch and opener ~= closer then is_close = true end
    end
    local rs = doc.sel.ranges
    local c = cursor(buf, rs[doc.sel.primary])
    local after = buf:char(c)
    if (is_close or close_of_open == ch) and after == ch then
        return each(function(r)
            local pos = buf:right(cursor(buf, r))
            if buf:right(from(r)) >= to(r) then return range(pos, pos) end
            return range(r.anchor, buf:right(r.head))
        end)
    end
    if close_of_open then
        local function alnum(s) return s ~= '' and s:match('^[%w_]') ~= nil end
        local before = c > 0 and buf:char(buf:left(c)) or ''
        local closer = not alnum(after)
        if close_of_open == ch then closer = closer and not alnum(before) end
        if closer then
            return insert_text(function() return ch .. close_of_open, #ch end)
        end
    end
    insert_text(function() return ch end)
end

do
    -- What blink's buffer source keeps: words of 3 chars or more.
    local WORDS = '[\\p{L}\\p{N}_]{3,}'
    local WORD_CHARS = '_'
    local NAME_CHARS = '_.-'
    -- blink's list.max_items is 200; 50 is more than a menu of 10 rows can scroll through.
    local MAX_ITEMS = 50

    local function word_start(buf, pos)
        while pos > 0 and buf:char_class(buf:left(pos), WORD_CHARS) == 'word' do
            pos = buf:left(pos)
        end
        return pos
    end

    local function word_end(buf, pos, chars)
        while buf:char_class(pos, chars) == 'word' do
            pos = buf:right(pos)
        end
        return pos
    end

    -- The folder named before `c` on its line, up to its last `/`, and where the name after it starts.
    local function typed_path(buf, c)
        local before = buf:slice(buf:bol(buf:line_at(c)), c)
        local token = before:match('[^%s\'"`()%[%]{}<>,;=]*$')
        local dir = token:match('^(.*/)')
        if not dir then return nil end
        return dir, c - (#token - #dir)
    end

    local function folder_of(d)
        local path = d.file.path
        if not path then return cwd end
        return path:match('^(.*)/') or '.'
    end

    -- keyword.range = 'full': the whole word around the cursor goes, the part after it too.
    local function context()
        local buf = doc.buf
        local c = cursor(buf, doc.sel.ranges[doc.sel.primary])
        local dir, name_at = typed_path(buf, c)

        if dir then
            return {
                key = 'path ' .. doc.id .. ' ' .. name_at .. ' ' .. dir,
                dir = dir,
                from = name_at,
                cursor = c,
                to = word_end(buf, c, NAME_CHARS),
            }
        end

        local s = word_start(buf, c)
        return {
            key = 'word ' .. doc.id .. ' ' .. s,
            from = s,
            cursor = c,
            to = word_end(buf, c, WORD_CHARS),
        }
    end

    -- Every distinct word of every open buffer, but the one being typed.
    local function words(typing_at)
        local items, seen = {}, {}

        for _, d in ipairs(docs) do
            local buf = d.buf
            local v = buf.version
            local spans = coroutine.yield({ 'search', buf, WORDS })

            if buf.version == v then
                for _, span in ipairs(spans) do
                    local word = buf:slice(span.from, span.to)
                    local typing = d == doc and span.from == typing_at
                    if not seen[word] and not typing then
                        seen[word] = true
                        table.insert(items, { label = word, kind = 'Text' })
                    end
                end
            end
        end

        return items
    end

    -- What is in `dir`, from the doc's folder when it is relative. Hidden ones stay out, as blink's
    -- show_hidden_files_by_default = false.
    local function paths(dir)
        local full = dir
        if dir:sub(1, 1) ~= '/' then full = folder_of(doc) .. '/' .. dir end

        local found = coroutine.yield({ 'walk', full, depth = 1, skip_hidden = true })

        local items = {}
        for _, path in ipairs(found or {}) do
            local kind = 'File'
            if path:sub(-1) == '/' then kind = 'Folder' end
            table.insert(items, { label = path, kind = kind })
        end

        return items
    end

    function completion.close()
        completion.open = false
        completion.ctx = nil
    end

    -- An item matches by its filter text, which a language server may set apart from its label.
    local function matcher_of(items)
        local labels = {}
        for i, item in ipairs(items) do
            labels[i] = item.filter or item.label
        end
        return gauchito.matcher(labels)
    end

    local function refilter()
        local ctx = completion.ctx
        local query = doc.buf:slice(ctx.from, ctx.cursor)
        local hits = coroutine.yield({ 'match', completion.matcher, query, MAX_ITEMS })

        completion.hits = hits
        completion.choice, completion.offset = 1, 0
        completion.open = #hits > 0
    end

    -- After every key in insert mode and on entering it: the menu shows what completes the word or
    -- the path before the cursor, whether it was typed or reached by moving, and closes where there
    -- is none. `C-e` closes it until the cursor leaves that word; `forced`, from `C-x`, opens it
    -- with no word begun yet.
    function completion.update(forced)
        if mode ~= 'insert' then return completion.close() end

        local ctx = context()
        local begun = ctx.cursor > ctx.from or ctx.dir ~= nil

        if completion.dismissed ~= ctx.key or forced then completion.dismissed = nil end
        if completion.dismissed then return completion.close() end
        if not begun and not forced then return completion.close() end

        -- The language's `word-completion`: whether the words of the open buffers complete at all,
        -- and how long the word typed has to be first. A forced menu doesn't wait.
        local setting = doc.language and doc.language['word-completion'] or {}
        local worded = setting.enable ~= false and (forced or ctx.cursor - ctx.from >= (setting['trigger-length'] or 1))

        if not completion.ctx or completion.ctx.key ~= ctx.key then
            completion.worded = worded
            local items
            if ctx.dir then
                items = paths(ctx.dir)
            elseif not worded then
                items = {}
            else
                items = words(ctx.from)
                Lsp.complete(doc, ctx)
            end

            completion.items = items
            completion.matcher = matcher_of(items)
        elseif worded and not completion.worded and not ctx.dir then
            completion.worded = true
            for _, item in ipairs(words(ctx.from)) do
                table.insert(completion.items, item)
            end
            completion.matcher = matcher_of(completion.items)
        end

        completion.ctx = ctx
        refilter()
    end

    -- The language server's answer for the word `key` names, ahead of the words, while the menu is
    -- still on that word.
    -- The items one source answered take the place of the ones it gave before, next to everyone
    -- else's.
    function completion.add(key, items, source)
        if mode ~= 'insert' or not completion.ctx or completion.ctx.key ~= key then return end

        for _, item in ipairs(completion.items) do
            if item.lsp ~= source then table.insert(items, item) end
        end

        completion.items = items
        completion.matcher = matcher_of(items)
        refilter()
    end

    local function step(buf, pos, count, forward)
        for _ = 1, count do
            if forward then
                pos = buf:right(pos)
            else
                pos = buf:left(pos)
            end
        end
        return pos
    end

    -- At every cursor with the same text around it as the primary's, as Helix completes; the
    -- others are left as they are.
    local function accept()
        local ctx = completion.ctx
        local item = completion.items[completion.hits[completion.choice].index]
        local buf = doc.buf
        local before, after = buf:slice(ctx.from, ctx.cursor), buf:slice(ctx.cursor, ctx.to)
        local back, ahead = graphemes(buf, ctx.from, ctx.cursor), graphemes(buf, ctx.cursor, ctx.to)

        local rs, primary = ranges()
        local changes, which = {}, {}

        for i, r in ipairs(rs) do
            local c = cursor(buf, r)
            local s, e = step(buf, c, back, false), step(buf, c, ahead, true)
            if buf:slice(s, c) == before and buf:slice(c, e) == after then
                table.insert(changes, { s, e, item.text or item.label })
                table.insert(which, i)
            end
        end

        local spans = edit(changes)
        for j, span in ipairs(spans) do
            rs[which[j]] = range(span[2], span[2])
        end
        set(rs, primary)

        completion.close()
    end

    -- The keymap of the old blink setup. Answers whether the menu took the key.
    function completion.key(key)
        if not completion.open then return false end

        local name = keymap.name(key)

        local count = #completion.hits

        if name == 'C-n' then
            completion.choice = completion.choice % count + 1
        elseif name == 'C-p' then
            completion.choice = (completion.choice - 2) % count + 1
        elseif name == 'C-y' then
            accept()
        elseif name == 'C-e' then
            completion.dismissed = completion.ctx.key
            completion.close()
        else
            return false
        end

        return true
    end
end

command('insert_newline', 'Insert newline char', function()
    local buf = doc.buf
    local rs, primary = ranges()
    local changes, offsets, appending = {}, {}, {}
    for i, r in ipairs(rs) do
        local c = cursor(buf, r)
        appending[i] = c > r.anchor
        local n = buf:line_at(c)
        local bol = buf:bol(n)
        local line_before = buf:slice(bol, c)
        local token = comment_token(buf, n)
        local indent = token and buf:line(n):match('^[ \t]*') or indent_like(doc, line_before)
        local keep = line_before:match('^(.-)[ \t]*$')
        local cut = bol + #keep
        local prev, nxt = keep:sub(-1), buf:char(c)
        local text, off
        if token and keep ~= '' then
            text = doc.newline .. indent .. token .. ' '
            off = #text
        elseif (doc.pairs or languages.auto_pairs)[prev] and (doc.pairs or languages.auto_pairs)[prev] == nxt and prev ~= nxt then
            text = doc.newline .. indent .. doc.unit .. doc.newline .. indent
            off = #doc.newline + #indent + #doc.unit
        else
            text = doc.newline .. indent
            off = #text
        end
        changes[i] = { cut, c, text }
        offsets[i] = off
    end
    edit(changes)
    -- Helix's insert_newline: a range that appends grows by the new text, one that inserts slides
    -- past it; `g` is how far the ranges before moved the text.
    local out, g = {}, 0
    for i, r in ipairs(rs) do
        local cut, c, text = changes[i][1], changes[i][2], changes[i][3]
        local shift = offsets[i] - (c - cut)
        if appending[i] then
            out[i] = range(r.anchor + g, r.head + shift + g)
        else
            out[i] = range(r.anchor + shift + g, r.head + shift + g)
        end
        g = g + #text - (c - cut)
    end
    doc.indented = true
    set(out, primary)
end)

local function step_insert(step)
    return function()
        local buf = doc.buf
        each(function(r)
            local c = step(buf, cursor(buf, r))
            return range(c, c)
        end)
    end
end
command('move_char_back', 'Move back a char', step_insert(function(buf, c) return buf:left(c) end))
command('move_char_forward', 'Move forward a char', step_insert(function(buf, c) return buf:right(c) end))
command('move_subword_back', 'Move back a subword', step_insert(function(buf, c) return Word.prev_start(buf, c, true) end))
command('move_subword_forward', 'Move forward a subword', step_insert(function(buf, c) return Word.next_start(buf, c, true) end))
command('move_word_back', 'Move back a word', step_insert(function(buf, c) return Word.prev_start(buf, c, false) end))
command('move_word_forward', 'Move forward a word', step_insert(function(buf, c) return Word.next_start(buf, c, false) end))

command('insert_tab', 'Insert tab char', function()
    insert_text(function() return doc.unit end)
end)

command('delete_char_backward', 'Delete previous char', function()
    local buf = doc.buf
    local changes = {}
    for i, r in ipairs(doc.sel.ranges) do
        local c = cursor(buf, r)
        local p = buf:left(c)
        local bol = buf:bol(buf:line_at(c))
        local lead = buf:slice(bol, c)
        if doc.unit ~= '\t' and c > bol and lead:match('^ +$') then
            local w = #doc.unit
            local cut = (#lead - 1) % w + 1
            p = c - cut
        end
        local q = c
        local prev, nxt = buf:char(p), buf:char(c)
        if (doc.pairs or languages.auto_pairs)[prev] and (doc.pairs or languages.auto_pairs)[prev] == nxt and c - p == #prev then q = buf:right(c) end
        changes[i] = { p, q, '' }
    end
    edit(changes)
end)
command('delete_word_backward', 'Delete previous subword', function()
    local buf = doc.buf
    local changes = {}
    for i, r in ipairs(doc.sel.ranges) do
        local c = cursor(buf, r)
        local bol = buf:bol(buf:line_at(c))
        -- A subword back, as `b`, never past the start of the line; at the start, only the line
        -- break.
        local start = math.max(Word.prev_start(buf, c, true), bol)
        if c == bol then start = buf:left(c) end
        changes[i] = { start, c, '' }
    end
    edit(changes)
end)

---------------------------------------------------------------------------------------------------
-- Pickers

local function open_at(path, line)
    local d, err = open(path)
    if not d then return fail(err) end
    jumplist.push()
    focus(d)
    if line then
        local pos = d.buf:bol(math.min(line, d.buf:line_count() - 1))
        set({ range(pos, pos) }, 1)
        align('center')
    end
end

---------------------------------------------------------------------------------------------------
-- Language servers, a client written on gau's processes, channels and JSON. One coroutine reads
-- each server and hands every answer to the channel of whoever asked; what the server says on its
-- own comes to the main loop as an `lsp` event. Documents open on the server once it is ready, and
-- every change after that goes as a didChange of the edits its batch answered.
do
    local NULL = gauchito.json.null
    local SEVERITIES = { 'error', 'warning', 'info', 'hint' }
    -- LSP's CompletionItemKind, by number.
    local KINDS = {
        'Text', 'Method', 'Function', 'Constructor', 'Field', 'Variable', 'Class', 'Interface',
        'Module', 'Property', 'Unit', 'Value', 'Enum', 'Keyword', 'Snippet', 'Color', 'File',
        'Reference', 'Folder', 'EnumMember', 'Constant', 'Struct', 'Event', 'Operator',
        'TypeParameter',
    }
    -- A server that dies this many times is left dead.
    local RESTARTS = 3
    -- How long quitting waits for each server to answer shutdown, and a rename for the edits that
    -- go with it, as Helix waits.
    local SHUTDOWN_MS = 1000
    local WILL_RENAME_MS = 5000
    -- How long a server gets to answer, in seconds, unless its `timeout` says: Helix's default.
    local TIMEOUT_S = 20
    -- How long a save waits for a formatter or a code action.
    local ON_SAVE_MS = 5000
    -- The features a language's `only-features` and `except-features` name, as Helix names them,
    -- with the capability a server answers each with.
    local PROVIDERS = {
        hover = 'hoverProvider',
        ['goto-definition'] = 'definitionProvider',
        completion = 'completionProvider',
        format = 'documentFormattingProvider',
        ['code-action'] = 'codeActionProvider',
        ['rename-symbol'] = 'renameProvider',
        ['goto-reference'] = 'referencesProvider',
        ['goto-declaration'] = 'declarationProvider',
        ['goto-type-definition'] = 'typeDefinitionProvider',
        ['goto-implementation'] = 'implementationProvider',
        ['document-symbols'] = 'documentSymbolProvider',
        ['workspace-symbols'] = 'workspaceSymbolProvider',
        ['signature-help'] = 'signatureHelpProvider',
    }

    -- Servers that couldn't start, by name, with why. They aren't tried again.
    Lsp.unavailable = {}

    Lsp.STYLES = {
        error = { fg = 'red' },
        warning = { fg = 'yellow' },
        info = { fg = 'blue' },
        hint = { fg = 'dark-gray' },
    }

    local function value(v)
        if v == NULL then return nil end
        return v
    end

    local function absolute(path)
        if path:sub(1, 1) == '/' then return path end
        return cwd .. '/' .. path
    end

    local function uri_of(path)
        local encoded = absolute(path):gsub('[^%w%-%._~/]', function(c) return string.format('%%%02X', c:byte()) end)
        return 'file://' .. encoded
    end

    local function path_of(uri)
        local path = uri:gsub('^file://', ''):gsub('%%(%x%x)', function(h) return string.char(tonumber(h, 16)) end)
        return path
    end

    -- How long `text` is in the server's units: bytes, or UTF-16 code units, where a char past
    -- U+FFFF takes two.
    local function units(text, encoding)
        if encoding == 'utf-8' then return #text end

        local n = 0
        for _, c in utf8.codes(text) do
            if c > 0xFFFF then
                n = n + 2
            else
                n = n + 1
            end
        end
        return n
    end

    local function position(buf, pos, encoding)
        local line = buf:line_at(pos)
        return { line = line, character = units(buf:slice(buf:bol(line), pos), encoding) }
    end

    local function byte_of(buf, p, encoding)
        local line = math.min(p.line, buf:line_count() - 1)
        local bol, eol = buf:bol(line), buf:eol(line)

        local count = 0
        for at, c in utf8.codes(buf:slice(bol, eol)) do
            if count >= p.character then return bol + at - 1 end
            if encoding == 'utf-8' then
                count = count + #utf8.char(c)
            elseif c > 0xFFFF then
                count = count + 2
            else
                count = count + 1
            end
        end
        return eol
    end

    -- An edit as a didChange takes it. Edits go left to right, so where one starts is where it is
    -- now, and where the text it took out ended is that start moved over `removed`.
    local function change_of(buf, e, encoding)
        local start = position(buf, e.from, encoding)
        local stop = { line = start.line, character = start.character + units(e.removed, encoding) }

        local _, breaks = e.removed:gsub('\n', '')
        if breaks > 0 then
            stop = { line = start.line + breaks, character = units(e.removed:match('[^\n]*$'), encoding) }
        end

        return { range = { start = start, ['end'] = stop }, text = buf:slice(e.from, e.new_to) }
    end

    local function send(server, message)
        message.jsonrpc = '2.0'
        local body = gauchito.json.encode(message)
        coroutine.yield({ 'send', server.process, 'Content-Length: ' .. #body .. '\r\n\r\n' .. body })
    end

    local function notify_server(server, method, params) send(server, { method = method, params = params }) end

    -- Sends a request and answers its result, or nil when it failed, the server died or `ms` went
    -- by first. `job.id` is the request's id while it waits, for whoever cancels it.
    local function request(server, method, params, job, ms)
        ms = ms or server.timeout
        server.next_id = server.next_id + 1
        local id = server.next_id
        local answer = gauchito.channel()
        server.pending[id] = answer
        if job then job.id = id end

        local timer
        if ms then
            timer = coroutine.create(function()
                coroutine.yield({ 'sleep', ms })
                coroutine.yield({ 'send', answer, { error = 'timeout' } })
            end)
            coroutine.yield(timer)
        end

        send(server, { id = id, method = method, params = params })
        local message = coroutine.yield({ 'recv', answer })
        server.pending[id] = nil
        if timer then coroutine.yield({ 'cancel', timer }) end

        if not message or message.error then return nil end
        return value(message.result)
    end

    -- What the server asks of the editor, answered as Helix does.
    local function answer(server, message)
        local method, result = message.method, NULL

        if method == 'workspace/configuration' then
            result = gauchito.json.array({})
            for i, item in ipairs(message.params.items) do
                local config = server.config
                for part in (value(item.section) or ''):gmatch('[^.]+') do
                    config = type(config) == 'table' and config[part] or nil
                end
                result[i] = config or NULL
            end
        elseif method == 'workspace/workspaceFolders' then
            result = { { uri = uri_of(server.root), name = server.root:match('[^/]+$') } }
        elseif method == 'workspace/applyEdit' then
            coroutine.yield({ 'post', { kind = 'lsp', server = server, apply = message.params.edit } })
            result = { applied = true }
        elseif method == 'client/registerCapability' then
            for _, registration in ipairs(message.params.registrations) do
                if registration.method == 'workspace/didChangeWatchedFiles' then
                    server.watchers[registration.id] = registration.registerOptions.watchers
                end
            end
        elseif method == 'client/unregisterCapability' then
            for _, registration in ipairs(message.params.unregisterations) do
                server.watchers[registration.id] = nil
            end
        elseif method ~= 'window/workDoneProgress/create' and method ~= 'window/showMessageRequest' then
            send(server, { id = message.id, error = { code = -32601, message = 'method not found' } })
            return
        end

        send(server, { id = message.id, result = result })
    end

    local function read(server)
        while true do
            local header = coroutine.yield({ 'recv', server.process, upto = '\r\n\r\n' })
            if not header then break end

            local length = tonumber(header:match('[Cc]ontent%-[Ll]ength: *(%d+)'))
            local body = coroutine.yield({ 'recv', server.process, n = length })
            if not body then break end

            local message = gauchito.json.decode(body)
            if message and message.method and value(message.id) ~= nil then
                answer(server, message)
            elseif message and message.method then
                coroutine.yield({ 'post', { kind = 'lsp', server = server, message = message } })
            elseif message and server.pending[message.id] then
                coroutine.yield({ 'send', server.pending[message.id], message })
            end
        end

        for _, waiting in pairs(server.pending) do
            coroutine.yield({ 'close', waiting })
        end
        coroutine.yield({ 'post', { kind = 'lsp', server = server, died = true } })
    end

    local function has(list, name)
        for _, other in ipairs(list) do
            if other == name then return true end
        end
        return false
    end

    -- A document has a client for each server of its language: { server, only, except, opened,
    -- version }, in the order the language lists them.
    local function client_of(d, server)
        for _, client in ipairs(d.lsp and d.lsp.clients or {}) do
            if client.server == server then return client end
        end
    end

    -- Whether the language lets this server do `feature` and the server says it can.
    local function serves(client, feature)
        if client.only and not has(client.only, feature) then return false end
        if client.except and has(client.except, feature) then return false end

        local provider = PROVIDERS[feature]
        if not provider then return true end

        local answer = client.server.capabilities and value(client.server.capabilities[provider])
        return answer ~= nil and answer ~= false
    end

    -- The clients of `d` that are up and serve `feature`, the first one of the language first.
    local function serving(d, feature)
        local list = {}
        for _, client in ipairs(d.lsp and d.lsp.clients or {}) do
            if client.opened and client.server.ready and serves(client, feature) then table.insert(list, client) end
        end
        return list
    end

    local function open_doc(client, d)
        client.version, client.opened = 0, true
        notify_server(client.server, 'textDocument/didOpen', {
            textDocument = { uri = d.lsp.uri, languageId = d.lsp.id, version = 0, text = d.buf:slice(0, d.buf:len()) },
        })
    end

    local watch_root

    local function initialize(server)
        local result = request(server, 'initialize', {
            processId = NULL,
            clientInfo = { name = 'gauchito' },
            rootUri = uri_of(server.root),
            rootPath = server.root,
            workspaceFolders = { { uri = uri_of(server.root), name = server.root:match('[^/]+$') } },
            initializationOptions = server.config,
            capabilities = {
                general = { positionEncodings = { 'utf-8', 'utf-16' } },
                workspace = {
                    configuration = true,
                    workspaceFolders = true,
                    didChangeWatchedFiles = { dynamicRegistration = true },
                    fileOperations = { willRename = true, didRename = true, didCreate = true, didDelete = true },
                    workspaceEdit = { documentChanges = true },
                    applyEdit = true,
                    executeCommand = {},
                },
                textDocument = {
                    synchronization = { didSave = true },
                    completion = { completionItem = { snippetSupport = false } },
                    hover = { contentFormat = { 'plaintext', 'markdown' } },
                    definition = {},
                    declaration = {},
                    typeDefinition = {},
                    implementation = {},
                    documentSymbol = { hierarchicalDocumentSymbolSupport = true },
                    signatureHelp = {
                        signatureInformation = {
                            parameterInformation = { labelOffsetSupport = true },
                            activeParameterSupport = true,
                        },
                    },
                    references = {},
                    rename = {},
                    formatting = {},
                    codeAction = {
                        codeActionLiteralSupport = {
                            codeActionKind = { valueSet = { 'quickfix', 'refactor', 'source', 'source.organizeImports', 'source.fixAll' } },
                        },
                        resolveSupport = { properties = { 'edit' } },
                    },
                    publishDiagnostics = { versionSupport = true },
                },
            },
        })
        if not result then return end

        server.capabilities = result.capabilities
        server.encoding = value(result.capabilities.positionEncoding) or 'utf-16'
        notify_server(server, 'initialized', {})
        if server.config then notify_server(server, 'workspace/didChangeConfiguration', { settings = server.config }) end

        server.ready = true
        for _, d in ipairs(server.docs) do
            open_doc(client_of(d, server), d)
        end

        watch_root(server)
    end

    -- A server that can't start is left out of every document, and of the next ones, without a
    -- word: most languages name servers that aren't installed. `gau --health` says which.
    local function drop(server, why)
        Lsp.unavailable[server.name] = why
        Lsp.servers[server.key] = nil
        for _, d in ipairs(server.docs) do
            for i, client in ipairs(d.lsp.clients) do
                if client.server == server then
                    table.remove(d.lsp.clients, i)
                    break
                end
            end
        end
    end

    local function start(server)
        coroutine.yield({ 'mkdir', gauchito.dirs.state, parents = true })

        local spec = languages.servers[server.name]
        local request_spawn = {
            'spawn',
            spec.command,
            cwd = server.root,
            env = spec.environment,
            stderr = gauchito.dirs.state .. '/' .. server.name .. '.log',
        }
        for _, arg in ipairs(spec.args or {}) do
            table.insert(request_spawn, arg)
        end

        local process, err = coroutine.yield(request_spawn)
        if not process then return drop(server, err) end

        server.process, server.config = process, spec.config
        server.timeout = (spec.timeout or TIMEOUT_S) * 1000
        server.next_id, server.pending, server.ready, server.watchers = 0, {}, false, {}
        coroutine.yield(coroutine.create(function() read(server) end))
        coroutine.yield(coroutine.create(function() initialize(server) end))
    end

    -- The closest folder above `path` that holds one of `roots`, or the folder gau started in.
    local function root_of(path, roots)
        local dir = absolute(path):match('^(.*)/[^/]*$')
        while dir and dir ~= '' do
            for _, name in ipairs(roots) do
                if coroutine.yield({ 'stat', dir .. '/' .. name }) then return dir end
            end
            dir = dir:match('^(.*)/[^/]*$')
        end
        return cwd
    end

    -- Helix's `required-root-patterns`: the server starts only where the root holds a file one of
    -- them matches.
    local function required(spec, root)
        local patterns = spec['required-root-patterns']
        if not patterns or #patterns == 0 then return true end

        for _, name in ipairs(coroutine.yield({ 'walk', root, depth = 1 }) or {}) do
            for _, pattern in ipairs(patterns) do
                if gauchito.glob(pattern, name) then return true end
            end
        end
        return false
    end

    -- Every server the language lists and that can run gets the document, as Helix does; which
    -- one answers what is `serving`'s.
    function Lsp.attach(d)
        local path = d.file.path
        local language = path and languages.of(path, d.buf:line(0))
        if not language then return end

        local id = language['language-id'] or language.name
        local root = root_of(path, language.roots or {})
        d.lsp = { uri = uri_of(path), id = id, language = language, clients = {} }

        for _, entry in ipairs(language['language-servers'] or {}) do
            local name = type(entry) == 'table' and entry.name or entry
            local spec = languages.servers[name]
            if spec and not Lsp.unavailable[name] and required(spec, root) then
                local key = name .. ' ' .. root
                local server = Lsp.servers[key]
                local fresh = not server
                if fresh then
                    server = { name = name, key = key, root = root, docs = {}, restarts = 0 }
                    Lsp.servers[key] = server
                end

                local client = { server = server, opened = false, version = 0, marks = {}, kept = {} }
                if type(entry) == 'table' then
                    client.only, client.except = entry['only-features'], entry['except-features']
                end
                table.insert(d.lsp.clients, client)
                table.insert(server.docs, d)

                if fresh then
                    start(server)
                elseif server.ready then
                    open_doc(client, d)
                end
            end
        end
    end

    -- A server's diagnostics, as marks on the text.
    local forget, publish
    do
        local function marks_of(d, server, diagnostics)
            local marks = {}
            for _, diagnostic in ipairs(diagnostics) do
                local from = byte_of(d.buf, diagnostic.range.start, server.encoding)
                local to = byte_of(d.buf, diagnostic.range['end'], server.encoding)
                table.insert(marks, {
                    from = from,
                    to = math.max(from, to),
                    data = {
                    severity = SEVERITIES[value(diagnostic.severity) or 1],
                    message = diagnostic.message,
                    source = value(diagnostic.source),
                    code = value(diagnostic.code) and tostring(diagnostic.code),
                },
                })
            end
            return marks
        end

        -- A list of diagnostics as text, to tell when a server sends the same ones again.
        local function print_of(diagnostics)
            local lines = {}
            for i, diagnostic in ipairs(diagnostics) do
                local r = diagnostic.range
                lines[i] = table.concat({
                    r.start.line,
                    r.start.character,
                    r['end'].line,
                    r['end'].character,
                    value(diagnostic.severity) or 1,
                    diagnostic.message,
                }, ' ')
            end
            return table.concat(lines, '\n')
        end

        -- A server's diagnostics take the place of the ones it sent before, and leave every other
        -- server's alone. The ones of a source in the language's `persistent-diagnostic-sources`
        -- stay as they are when the server sends the same ones again: their marks followed the text,
        -- and what the server repeats is where they were when it last checked, as clippy's on a save.
        local function place(d, client, diagnostics)
            local persistent = d.lsp.language['persistent-diagnostic-sources'] or {}
            local by_source, rest = {}, {}
            for _, diagnostic in ipairs(diagnostics) do
                local source = value(diagnostic.source)
                if source and has(persistent, source) then
                    by_source[source] = by_source[source] or {}
                    table.insert(by_source[source], diagnostic)
                else
                    table.insert(rest, diagnostic)
                end
            end

            local kept = {}
            for source, list in pairs(by_source) do
                local old, same = client.kept[source], print_of(list)
                if old and old.print == same then
                    kept[source] = old
                else
                    kept[source] = { print = same, ids = d.buf:mark(Lsp.ns, marks_of(d, client.server, list)) }
                end
            end
            for source, old in pairs(client.kept) do
                if kept[source] ~= old then d.buf:unmark(Lsp.ns, old.ids) end
            end

            d.buf:unmark(Lsp.ns, client.marks)
            client.marks = d.buf:mark(Lsp.ns, marks_of(d, client.server, rest))
            client.kept = kept
        end

        function publish(server, params)
            for _, d in ipairs(server.docs) do
                local client = client_of(d, server)
                local stale = value(params.version) and params.version ~= client.version
                if d.lsp.uri == params.uri and not stale and serves(client, 'diagnostics') then
                    place(d, client, params.diagnostics)
                end
            end
        end

        -- Takes a client's diagnostics off the text.
        function forget(d, client)
            d.buf:unmark(Lsp.ns, client.marks)
            for _, kept in pairs(client.kept) do
                d.buf:unmark(Lsp.ns, kept.ids)
            end
            client.marks, client.kept = {}, {}
        end
    end

    function Lsp.detach(d)
        if not d.lsp then return end

        for _, client in ipairs(d.lsp.clients) do
            local server = client.server
            for i, other in ipairs(server.docs) do
                if other == d then
                    table.remove(server.docs, i)
                    break
                end
            end
            if client.opened and server.ready then
                notify_server(server, 'textDocument/didClose', { textDocument = { uri = d.lsp.uri } })
            end
            forget(d, client)
        end
        d.lsp = nil
    end

    function Lsp.changed(d, edits)
        if not d.lsp or #edits == 0 then return end

        for _, client in ipairs(d.lsp.clients) do
            local server = client.server
            if client.opened and server.ready then
                local changes = {}
                for i, e in ipairs(edits) do
                    changes[i] = change_of(d.buf, e, server.encoding)
                end

                client.version = client.version + 1
                notify_server(server, 'textDocument/didChange', {
                    textDocument = { uri = d.lsp.uri, version = client.version },
                    contentChanges = changes,
                })
            end
        end
    end

    function Lsp.saved(d)
        if not d.lsp then return end

        for _, client in ipairs(d.lsp.clients) do
            if client.opened and client.server.ready then
                notify_server(client.server, 'textDocument/didSave', { textDocument = { uri = d.lsp.uri } })
            end
        end
    end

    local function restart(server)
        for _, d in ipairs(server.docs) do
            local client = client_of(d, server)
            forget(d, client)
            client.opened = false
        end

        server.ready = false
        if server.watch then coroutine.yield({ 'close', server.watch }) end
        server.restarts = server.restarts + 1
        if server.restarts > RESTARTS then return fail(server.name .. ' died ' .. RESTARTS .. ' times, left dead') end

        start(server)
    end

    local function hover_lines(contents)
        local text = contents
        if type(contents) == 'table' then
            text = contents.value or ''
            if contents[1] then
                local parts = {}
                for i, part in ipairs(contents) do
                    parts[i] = type(part) == 'table' and part.value or part
                end
                text = table.concat(parts, '\n')
            end
        end

        local lines = {}
        for line in (text .. '\n'):gmatch('(.-)\r?\n') do
            local fence = line:match('^```')
            local leading = #lines == 0 and line == ''
            if not fence and not leading then table.insert(lines, line) end
        end
        while #lines > 0 and lines[#lines] == '' do
            table.remove(lines)
        end
        return lines
    end

    local apply_edit

    local function jump_to(location, server)
        local uri = location.uri or location.targetUri
        local target = value(location.targetSelectionRange) or location.range
        local d, err = open(path_of(uri))
        if not d then return fail(err) end

        local pos = byte_of(d.buf, target.start, server.encoding)
        jumplist.push()
        focus(d)
        set({ range(pos, pos) }, 1)
        align('center')
    end

    function Lsp.receive(event)
        local server, message = event.server, event.message

        if event.died then return restart(server) end
        if event.completion then
            return completion.add(event.completion.key, event.completion.items, event.completion.source)
        end
        if event.apply then return apply_edit(server, event.apply) end
        if event.hover then
            event.hover.kind = 'hover'
            Lsp.shown = event.hover
            return
        end
        if event.definition then return jump_to(event.definition, server) end
        if event.signature ~= nil then
            Lsp.signed = mode == 'insert' and event.signature or nil
            return
        end

        if message.method == 'textDocument/publishDiagnostics' then
            publish(server, message.params)
        elseif message.method == 'window/showMessage' and message.params.type == 1 then
            fail(server.name .. ': ' .. message.params.message)
        end
    end

    -- Asks in the background, so typing goes on while the server thinks. A newer ask of the same
    -- kind cancels the older one, on gau's side and on the server's.
    local jobs = {}

    local function ask(kind, client, method, params, answered, always)
        local old = jobs[kind]
        if old then
            coroutine.yield({ 'cancel', old.co })
            if old.id then
                old.server.pending[old.id] = nil
                notify_server(old.server, '$/cancelRequest', { id = old.id })
            end
        end

        local server = client.server
        local job = { server = server }
        job.co = coroutine.create(function()
            local result = request(server, method, params, job)
            job.id = nil
            if jobs[kind] == job then jobs[kind] = nil end
            if result or always then answered(result) end
        end)
        jobs[kind] = job
        coroutine.yield(job.co)
    end

    local function at_cursor(d, client)
        local pos = cursor(d.buf, d.sel.ranges[d.sel.primary])
        return { textDocument = { uri = d.lsp.uri }, position = position(d.buf, pos, client.server.encoding) }
    end

    -- Every server that completes is asked, and each one's items come in on their own.
    function Lsp.complete(d, ctx)
        for _, client in ipairs(serving(d, 'completion')) do
            local server = client.server
            local params = { textDocument = { uri = d.lsp.uri }, position = position(d.buf, ctx.cursor, server.encoding) }
            ask('completion ' .. server.key, client, 'textDocument/completion', params, function(result)
                local items = {}
                for _, raw in ipairs(result.items or result) do
                    local edit = value(raw.textEdit)
                    table.insert(items, {
                        label = raw.label,
                        filter = value(raw.filterText),
                        text = edit and edit.newText or value(raw.insertText) or raw.label,
                        kind = KINDS[value(raw.kind) or 1] or 'Text',
                        lsp = server.key,
                    })
                end
                coroutine.yield({ 'post', { kind = 'lsp', completion = { key = ctx.key, items = items, source = server.key } } })
            end)
        end
    end

    function Lsp.hover(d)
        local client = serving(d, 'hover')[1]
        if not client then return fail('No language server') end

        ask('hover', client, 'textDocument/hover', at_cursor(d, client), function(result)
            local lines = hover_lines(result.contents)
            if #lines > 0 then coroutine.yield({ 'post', { kind = 'lsp', hover = lines } }) end
        end)
    end

    function Lsp.definition(d)
        local client = serving(d, 'goto-definition')[1]
        if not client then return fail('No language server') end

        ask('definition', client, 'textDocument/definition', at_cursor(d, client), function(result)
            local location = result[1] or result
            if location.uri or location.targetUri then
                coroutine.yield({ 'post', { kind = 'lsp', server = client.server, definition = location } })
            end
        end)
    end

    -- The worst diagnostic on line `n`, for the gutter.
    function Lsp.severity_on(d, n)
        local worst
        for _, mark in ipairs(d.buf:marks_in(Lsp.ns, d.buf:bol(n), d.buf:eol(n))) do
            local severity = mark.data.severity
            if not worst or Lsp.RANK[severity] < Lsp.RANK[worst] then worst = severity end
        end
        return worst
    end

    Lsp.RANK = { error = 1, warning = 2, info = 3, hint = 4 }

    -- The worst diagnostic on line `n`, as its mark's data.
    function Lsp.worst_on(d, n)
        local worst
        for _, mark in ipairs(d.buf:marks_in(Lsp.ns, d.buf:bol(n), d.buf:eol(n))) do
            if not worst or Lsp.RANK[mark.data.severity] < Lsp.RANK[worst.severity] then worst = mark.data end
        end
        return worst
    end

    -- How many diagnostics `d` has of each severity.
    function Lsp.counts(d)
        local counts = {}
        for _, mark in ipairs(d.buf:marks_in(Lsp.ns, 0, d.buf:len())) do
            counts[mark.data.severity] = (counts[mark.data.severity] or 0) + 1
        end
        return counts
    end

    -- The underlines of line `n`. Diagnostics hide while typing, as with Neovim's
    -- update_in_insert off.
    function Lsp.spans_on(d, n)
        local spans = {}
        if mode == 'insert' then return spans end
        for _, mark in ipairs(d.buf:marks_in(Lsp.ns, d.buf:bol(n), d.buf:eol(n))) do
            if mark.from == mark.to then
                table.insert(spans, { at = mark.from, style = { underline = true } })
            else
                table.insert(spans, { from = mark.from, to = mark.to, style = { underline = true } })
            end
        end
        return spans
    end

    -- The diagnostic under the cursor, or else the worst one on its line.
    function Lsp.diagnostic_at(d, pos)
        local line = d.buf:line_at(pos)
        local found
        for _, mark in ipairs(d.buf:marks_in(Lsp.ns, d.buf:bol(line), d.buf:eol(line))) do
            local under = mark.from <= pos and pos <= mark.to
            if not found or (under and not found.under) or (under == found.under and Lsp.RANK[mark.data.severity] < Lsp.RANK[found.severity]) then
                found = { severity = mark.data.severity, message = mark.data.message, under = under }
            end
        end
        return found
    end

    -- The diagnostics under `pos`, or else the ones on its line, the worst first, as the lines of a
    -- popup with a style each: its source, its message and its code.
    function Lsp.diagnostics_shown(d, pos)
        local line = d.buf:line_at(pos)
        local under, on_line = {}, {}
        for _, mark in ipairs(d.buf:marks_in(Lsp.ns, d.buf:bol(line), d.buf:eol(line))) do
            table.insert(on_line, mark)
            if mark.from <= pos and pos <= mark.to then table.insert(under, mark) end
        end

        local marks = #under > 0 and under or on_line
        if #marks == 0 then return nil end
        table.sort(marks, function(a, b) return Lsp.RANK[a.data.severity] < Lsp.RANK[b.data.severity] end)

        local shown = { kind = 'diagnostics', styles = {} }
        for _, mark in ipairs(marks) do
            local source = mark.data.source and mark.data.source .. ': ' or ''
            local code = mark.data.code and ' [' .. mark.data.code .. ']' or ''
            for text in (source .. mark.data.message .. code .. '\n'):gmatch('(.-)\r?\n') do
                table.insert(shown, text)
                shown.styles[#shown] = Lsp.STYLES[mark.data.severity]
            end
        end
        return shown
    end

    -- Every diagnostic of the documents in `list`, in the order of the text.
    function Lsp.diagnostics(list)
        local found = {}
        for _, d in ipairs(list) do
            for _, mark in ipairs(d.buf:marks_in(Lsp.ns, 0, d.buf:len())) do
                table.insert(found, {
                    doc = d,
                    pos = mark.from,
                    line = d.buf:line_at(mark.from),
                    severity = mark.data.severity,
                    message = mark.data.message:match('[^\n]*'),
                })
            end
        end
        return found
    end

    -- The next diagnostic after `pos`, or the previous one before it, round the ends.
    function Lsp.next_diagnostic(d, pos, forward)
        local marks = d.buf:marks_in(Lsp.ns, 0, d.buf:len())
        if #marks == 0 then return nil end

        if forward then
            for _, mark in ipairs(marks) do
                if mark.from > pos then return mark.from end
            end
            return marks[1].from
        end

        for i = #marks, 1, -1 do
            if marks[i].from < pos then return marks[i].from end
        end
        return marks[#marks].from
    end

    -- Hover text in a box by the cursor, until the next key.
    function Lsp.draw_hover(f, cx, cy)
        local lines, w = {}, 0
        for i = 1, math.min(#Lsp.shown, f.h // 2) do
            lines[i] = Lsp.shown[i]
            w = math.max(w, width(lines[i]))
        end

        local box = ui.box(ui.popup(f, cx - 1, cy, math.min(w + 2, f.w), #lines + 2))
        for i, line in ipairs(lines) do
            box:text(0, i - 1, line, Lsp.shown.styles and Lsp.shown.styles[i])
        end
    end

    do
        -- FileChangeType, by the kind a watch answers.
        local CHANGE_TYPES = { created = 1, changed = 2, removed = 3 }
        -- What a server's root watch leaves out: version control and build output.
        local UNWATCHED = { '.git', 'target', 'node_modules' }

        -- A watcher's globPattern is a glob over the absolute path, or { baseUri, pattern } under a
        -- folder; `kind` is a bit set of create 1, change 2 and delete 4, all three when left out.
        local function watched(server, path, change)
            local bit = ({ 1, 2, 4 })[change]
            for _, watchers in pairs(server.watchers) do
                for _, watcher in ipairs(watchers) do
                    local glob, kind = watcher.globPattern, value(watcher.kind) or 7
                    if type(glob) == 'table' then
                        local base = type(glob.baseUri) == 'table' and glob.baseUri.uri or glob.baseUri
                        glob = path_of(base) .. '/' .. glob.pattern
                    end
                    if kind & bit ~= 0 and gauchito.glob(glob, path) then return true end
                end
            end
            return false
        end

        -- Tells the server what changed under its root, of what its watchers ask for, until the watch
        -- closes. It runs in the coroutine that initialized the server.
        function watch_root(server)
            local w = coroutine.yield({ 'watch', server.root, exclude = UNWATCHED })
            if not w then return end
            server.watch = w

            while true do
                local batch = coroutine.yield({ 'recv', w })
                if not batch then return end

                local changes = {}
                for _, change in ipairs(batch) do
                    local kind = CHANGE_TYPES[change.kind]
                    if watched(server, change.path, kind) then table.insert(changes, { uri = uri_of(change.path), type = kind }) end
                end
                if #changes > 0 then notify_server(server, 'workspace/didChangeWatchedFiles', { changes = changes }) end
            end
        end
    end

    -- A server's TextEdits land in `d` as one undo step.
    local function apply_text_edits(d, server, edits)
        local changes = {}
        for _, e in ipairs(edits) do
            local from = byte_of(d.buf, e.range.start, server.encoding)
            local to = byte_of(d.buf, e.range['end'], server.encoding)
            table.insert(changes, { from, to, e.newText })
        end
        d.history:edit(changes)
        d.history:commit()
    end

    -- A WorkspaceEdit lands in the files it names, opening the ones that aren't, as one undo step
    -- each, unsaved.
    function apply_edit(server, edit)
        local by_uri = {}
        for uri, edits in pairs(value(edit.changes) or {}) do
            by_uri[uri] = edits
        end
        for _, change in ipairs(value(edit.documentChanges) or {}) do
            if change.textDocument then by_uri[change.textDocument.uri] = change.edits end
        end

        for uri, edits in pairs(by_uri) do
            local d, err = open(path_of(uri))
            if not d then return fail(err) end

            apply_text_edits(d, server, edits)
        end
    end

    do
        -- With the first server that formats, waiting for it. Answers whether there was one.
        local function by_server(d)
            local client = serving(d, 'format')[1]
            if not client then return false end

            local server = client.server
            local edits = request(server, 'textDocument/formatting', {
                textDocument = { uri = d.lsp.uri },
                options = { tabSize = d.tw, insertSpaces = d.unit ~= '\t' },
            }, nil, ON_SAVE_MS)
            if edits and #edits > 0 then apply_text_edits(d, server, edits) end
            return true
        end

        -- Formats the whole of `d` as Helix does: with the language's `formatter`, a program that
        -- takes the text on its stdin and answers it formatted, or else with a language server.
        function Lsp.format(d)
            local formatter = d.language and d.language.formatter
            if not formatter then
                if by_server(d) then return true end
                return nil, 'no formatter for this file'
            end

            local run = { 'run', formatter.command, input = d.buf }
            if d.file.path then run.cwd = absolute(d.file.path):match('^(.*)/') end
            for _, arg in ipairs(formatter.args or {}) do
                table.insert(run, arg)
            end

            local out, err = coroutine.yield(run)
            if not out then return nil, err end
            if out.code ~= 0 then return nil, formatter.command .. ': ' .. (out.stderr:match('[^\n]+') or 'failed') end

            d.history:replace(out.stdout)
            d.history:commit()
            return true
        end
    end

    do
        local function execute(server, command)
            request(server, 'workspace/executeCommand', { command = command.command, arguments = command.arguments }, nil, ON_SAVE_MS)
        end

        -- An action's edits are applied and its command runs, resolving it first when the server
        -- left the edits for later.
        local function perform(server, action)
            if type(action.command) == 'string' then return execute(server, action) end

            local provider = value(server.capabilities.codeActionProvider)
            local resolves = type(provider) == 'table' and value(provider.resolveProvider)
            if not value(action.edit) and resolves then
                action = request(server, 'codeAction/resolve', action, nil, ON_SAVE_MS) or action
            end
            if value(action.edit) then apply_edit(server, action.edit) end
            if value(action.command) then execute(server, action.command) end
        end

        local function actions(d, server, from, to, context)
            return request(server, 'textDocument/codeAction', {
                textDocument = { uri = d.lsp.uri },
                range = {
                    start = position(d.buf, from, server.encoding),
                    ['end'] = position(d.buf, to, server.encoding),
                },
                context = context,
            }, nil, ON_SAVE_MS) or {}
        end

        -- The actions of `kind` over the whole of `d`, from the first server that has any.
        local function act(d, kind)
            for _, client in ipairs(serving(d, 'code-action')) do
                local context = { diagnostics = gauchito.json.array({}), only = { kind }, triggerKind = 2 }
                local list = actions(d, client.server, 0, d.buf:len(), context)
                for _, action in ipairs(list) do
                    perform(client.server, action)
                end
                if #list > 0 then return end
            end
        end

        -- What every server offers for the primary selection of `d` and the diagnostics on it, each
        -- as { label, run }.
        function Lsp.actions(d)
            local r = d.sel.ranges[d.sel.primary]
            local from, to = math.min(r.anchor, r.head), math.max(r.anchor, r.head)
            local found = {}

            for _, client in ipairs(serving(d, 'code-action')) do
                local server = client.server
                local diagnostics = gauchito.json.array({})
                for _, mark in ipairs(d.buf:marks_in(Lsp.ns, from, to)) do
                    table.insert(diagnostics, {
                        range = {
                            start = position(d.buf, mark.from, server.encoding),
                            ['end'] = position(d.buf, mark.to, server.encoding),
                        },
                        message = mark.data.message,
                        severity = Lsp.RANK[mark.data.severity],
                        source = mark.data.source,
                        code = mark.data.code,
                    })
                end

                for _, action in ipairs(actions(d, server, from, to, { diagnostics = diagnostics, triggerKind = 1 })) do
                    if not value(action.disabled) then
                        table.insert(found, { label = action.title, run = function() perform(server, action) end })
                    end
                end
            end
            return found
        end

        -- The language's `code-actions-on-save`, each a kind like `source.organizeImports`, run before
        -- a save as Helix does.
        function Lsp.actions_on_save(d)
            if not d.lsp then return end

            for _, entry in ipairs(d.lsp.language['code-actions-on-save'] or {}) do
                local kind = type(entry) == 'table' and entry['code-action'] or entry
                local enabled = type(entry) ~= 'table' or entry.enabled ~= false
                if enabled then act(d, kind) end
            end
        end
    end

    -- Renames what is under the cursor to `name`, in every file the server says.
    function Lsp.rename(d, name)
        local client = serving(d, 'rename-symbol')[1]
        if not client then return fail('No language server') end

        local params = at_cursor(d, client)
        params.newName = name
        local edit = request(client.server, 'textDocument/rename', params, nil, ON_SAVE_MS)
        if edit then apply_edit(client.server, edit) end
    end

    -- Where what is under the cursor is used, each as { path, line }.
    function Lsp.references(d)
        local client = serving(d, 'goto-reference')[1]
        if not client then return fail('No language server') end

        local params = at_cursor(d, client)
        params.context = { includeDeclaration = true }
        local found = {}
        for _, location in ipairs(request(client.server, 'textDocument/references', params, nil, ON_SAVE_MS) or {}) do
            table.insert(found, { path = path_of(location.uri), line = location.range.start.line })
        end
        return found
    end

    -- Where `method` says what is under the cursor is: its declaration, the definition of its type
    -- or its implementations. Each as { path, line }, with the location to jump to.
    function Lsp.locations(d, feature, method)
        local client = serving(d, feature)[1]
        if not client then return fail('No language server') end

        local result = request(client.server, method, at_cursor(d, client), nil, ON_SAVE_MS) or {}
        if result.uri or result.targetUri then result = { result } end

        local found = {}
        for _, location in ipairs(result) do
            local target = value(location.targetSelectionRange) or location.range
            table.insert(found, {
                path = path_of(location.uri or location.targetUri),
                line = target.start.line,
                location = location,
                server = client.server,
            })
        end
        return found
    end

    function Lsp.jump(item) jump_to(item.location, item.server) end

    do
        -- LSP's SymbolKind, by number.
        local SYMBOLS = {
            'File', 'Module', 'Namespace', 'Package', 'Class', 'Method', 'Property', 'Field',
            'Constructor', 'Enum', 'Interface', 'Function', 'Variable', 'Constant', 'String', 'Number',
            'Boolean', 'Array', 'Object', 'Key', 'Null', 'EnumMember', 'Struct', 'Event', 'Operator',
            'TypeParameter',
        }

        -- The symbols of `d`, the ones inside another after it and a level deeper, each as
        -- { name, kind, line, depth }.
        function Lsp.symbols(d)
            local client = serving(d, 'document-symbols')[1]
            if not client then return fail('No language server') end

            local params = { textDocument = { uri = d.lsp.uri } }
            local result = request(client.server, 'textDocument/documentSymbol', params, nil, ON_SAVE_MS) or {}
            local found = {}
            local function walk(list, depth)
                for _, symbol in ipairs(list) do
                    local at = value(symbol.selectionRange) or symbol.location.range
                    table.insert(found, {
                        name = symbol.name,
                        kind = SYMBOLS[symbol.kind] or '',
                        line = at.start.line,
                        depth = depth,
                    })
                    walk(value(symbol.children) or {}, depth + 1)
                end
            end
            walk(result, 0)
            return found
        end

        -- The symbols of the project that match `query`, from every server of `d` that lists
        -- them, each as { name, kind, path, line }.
        function Lsp.workspace_symbols(d, query)
            local found = {}
            for _, client in ipairs(serving(d, 'workspace-symbols')) do
                local result = request(client.server, 'workspace/symbol', { query = query }, nil, ON_SAVE_MS) or {}
                for _, symbol in ipairs(result) do
                    local range = value(symbol.location.range)
                    table.insert(found, {
                        name = symbol.name,
                        kind = SYMBOLS[symbol.kind] or '',
                        path = path_of(symbol.location.uri),
                        line = range and range.start.line or 0,
                    })
                end
            end
            return found
        end
    end

    -- Asks for the signature of the call being typed, when `typed` is a char the server asks to
    -- be told of or a signature already shows; the answer comes as an event, false for none.
    function Lsp.signature(d, typed)
        local client = serving(d, 'signature-help')[1]
        if not client then return end

        local provider = value(client.server.capabilities.signatureHelpProvider)
        local triggers = type(provider) == 'table' and value(provider.triggerCharacters) or { '(', ',' }
        if not Lsp.signed and not (typed and has(triggers, typed)) then return end

        ask('signature', client, 'textDocument/signatureHelp', at_cursor(d, client), function(result)
            local signatures = result and value(result.signatures) or {}
            local signature = signatures[(value(result and result.activeSignature) or 0) + 1]
            if not signature then return coroutine.yield({ 'post', { kind = 'lsp', signature = false } }) end

            local shown = { label = signature.label }
            local active = value(signature.activeParameter) or value(result.activeParameter) or 0
            local parameter = (value(signature.parameters) or {})[active + 1]
            local label = parameter and parameter.label
            if type(label) == 'string' then
                shown.from, shown.to = signature.label:find(label, 1, true)
            elseif type(label) == 'table' then
                shown.from = utf8.offset(signature.label, label[1] + 1)
                shown.to = utf8.offset(signature.label, label[2] + 1) - 1
            end
            coroutine.yield({ 'post', { kind = 'lsp', signature = shown } })
        end, true)
    end

    -- The signature in a box over the cursor's row, the parameter being typed marked.
    function Lsp.draw_signature(f, cx, cy)
        local shown = Lsp.signed
        local w = math.min(width(shown.label) + 2, f.w)
        local y = cy >= 3 and cy - 3 or cy + 1
        local box = ui.box(f:region(math.max(math.min(cx - 1, f.w - w), 0), y, w, 3))
        box:text(0, 0, shown.label)
        if shown.from then
            local x = width(shown.label:sub(1, shown.from - 1))
            box:text(x, 0, shown.label:sub(shown.from, shown.to), { bold = true, underline = true })
        end
    end

    -- The servers of `d`, each with whether it is up, for whoever lists them.
    function Lsp.clients(d)
        local list = {}
        for _, client in ipairs(d.lsp and d.lsp.clients or {}) do
            table.insert(list, { name = client.server.name, ready = client.opened and client.server.ready })
        end
        return list
    end

    do
        -- Whether a server takes `method` of workspace.fileOperations for `path`, by its filters.
        local function takes(server, operation, path)
            local workspace = server.capabilities and value(server.capabilities.workspace)
            local operations = workspace and value(workspace.fileOperations)
            local options = operations and value(operations[operation])
            if not options then return false end

            for _, filter in ipairs(options.filters) do
                if gauchito.glob(filter.pattern.glob, path) then return true end
            end
            return false
        end

        local function running()
            local list = {}
            for _, server in pairs(Lsp.servers) do
                if server.ready then table.insert(list, server) end
            end
            return list
        end

        -- What Oil is about to do, in absolute paths.
        function Lsp.files(ops)
            local plan = { renames = {}, deleted = {} }

            for _, op in ipairs(ops.moves) do
                table.insert(plan.renames, { from = absolute(op.from), to = absolute(op.to) })
            end

            for _, path in ipairs(ops.deletes) do
                table.insert(plan.deleted, { absolute(path) })
            end

            return plan
        end

        -- Before the moves, each server that asks gets willRenameFiles and its edits are applied, as
        -- rust-analyzer fixes the `mod` and `use` lines of a moved module.
        function Lsp.will_rename(plan)
            for _, server in ipairs(running()) do
                local files = {}
                for _, rename in ipairs(plan.renames) do
                    if takes(server, 'willRename', rename.from) then
                        table.insert(files, { oldUri = uri_of(rename.from), newUri = uri_of(rename.to) })
                    end
                end

                if #files > 0 then
                    local edit = request(server, 'workspace/willRenameFiles', { files = files }, nil, WILL_RENAME_MS)
                    if edit then apply_edit(server, edit) end
                end
            end
        end

        -- After Oil applied `ops`: the did* notifications of fileOperations. What changed on disk
        -- reaches each server through the watch on its root, as any other change does.
        function Lsp.applied(plan, ops)
            local created, deleted = {}, {}

            for _, paths in ipairs(plan.deleted) do
                table.insert(deleted, paths[1])
            end
            for _, op in ipairs(ops.copies) do
                table.insert(created, absolute(op.to))
            end
            for _, op in ipairs(ops.creates) do
                table.insert(created, absolute(op.path))
            end

            for _, server in ipairs(running()) do
                local files = {}
                for _, rename in ipairs(plan.renames) do
                    if takes(server, 'didRename', rename.from) then
                        table.insert(files, { oldUri = uri_of(rename.from), newUri = uri_of(rename.to) })
                    end
                end
                if #files > 0 then notify_server(server, 'workspace/didRenameFiles', { files = files }) end

                for operation, paths in pairs({ didCreate = created, didDelete = deleted }) do
                    local list = {}
                    for _, path in ipairs(paths) do
                        if takes(server, operation, path) then table.insert(list, { uri = uri_of(path) }) end
                    end
                    local method = operation == 'didCreate' and 'workspace/didCreateFiles' or 'workspace/didDeleteFiles'
                    if #list > 0 then notify_server(server, method, { files = list }) end
                end
            end
        end
    end

    -- An open file that moved closes on its server under its old name and opens under the new one.
    function Lsp.moved(d)
        Lsp.detach(d)
        Lsp.attach(d)
    end

    -- Asks every server to shut down, waiting for each a while, then kills what is left.
    function Lsp.stop_all()
        for _, server in pairs(Lsp.servers) do
            if server.process and server.ready then
                server.restarts = RESTARTS + 1
                if server.watch then coroutine.yield({ 'close', server.watch }) end
                request(server, 'shutdown', nil, nil, SHUTDOWN_MS)
                notify_server(server, 'exit')
            end
            if server.process then coroutine.yield({ 'kill', server.process }) end
        end
    end
end

-- The list fills in as the walk finds the files, so a big folder shows its first ones at once.
local function file_picker(dir)
    picker({
        items = {},
        paths = true,
        stream = function(found)
            coroutine.yield({ 'walk', dir, ignore = true, exclude = { '.git' }, into = found })
        end,
        each = function(paths)
            local items = {}
            for _, path in ipairs(paths) do
                if path:sub(-1) ~= '/' then
                    table.insert(items, { label = path, path = dir == '.' and path or dir .. '/' .. path })
                end
            end
            return items
        end,
        preview = function(item) return file_preview(item.path) end,
        accept = function(item) open_at(item.path) end,
    })
end

local function buffer_directory()
    local path = doc.file.path
    return path and path:match('^(.*)/[^/]*$') or '.'
end

command('file_picker', 'Open file picker', function() file_picker('.') end)
command(
    'file_picker_in_current_buffer_directory',
    "Open file picker at current buffer's directory",
    function() file_picker(buffer_directory()) end
)

local function explorer(dir)
    local items = { { label = '../', path = dir .. '/..', dir = true } }
    for _, line in ipairs(coroutine.yield({ 'walk', dir, depth = 1, ignore = true, exclude = { '.git' } }) or {}) do
        table.insert(items, { label = line, path = dir .. '/' .. line:gsub('/$', ''), dir = line:sub(-1) == '/' })
    end
    picker({
        items = items,
        preview = function(item)
            if item.dir then return { text = '<directory>' } end
            return file_preview(item.path)
        end,
        accept = function(item)
            if item.dir then return explorer(item.path) end
            open_at(item.path)
        end,
    })
end
command('file_explorer', 'Open file explorer in workspace root', function() explorer('.') end)
command(
    'file_explorer_in_current_buffer_directory',
    "Open file explorer at current buffer's directory",
    function() explorer(buffer_directory()) end
)

---------------------------------------------------------------------------------------------------
-- Oil, as stevearc/oil.nvim: a folder is a buffer with one entry per line, a folder's name ending
-- in `/`, and writing it from the command palette does on disk what the edits say. A name changed
-- in place is a rename, a line deleted goes to the trash, a line typed new is a new file, or a
-- folder when it ends in `/`, and a name with `/` inside makes the folders on its way. A line cut
-- and pasted in another folder moves its entry there, and a line copied and pasted copies it. The
-- edits of every folder go together, after a confirmation. They aren't undone on disk: once
-- applied, each folder is listed again with no history.
--
-- An entry is the mark on its name, so its line can be edited as any text. A mark whose line was
-- deleted lands on a later line, so a line belongs to the last listed of the marks that start on
-- it. Each shown folder is watched, and listed again when it changes while it has no edits, or
-- once its edits are undone. Enter opens a file or a folder, `-` goes to the parent, `_` to the
-- root, and `C-c` back to the last file.

do
    local GRAVITY = { 'right', 'right' }
    local PASTED = 1e9
    local pasted = 0
    local TEMP = '.gau-'

    local function join(dir, name)
        if dir == '.' then return name end
        return dir .. '/' .. name
    end

    local function parent_of(path)
        if path == '.' then return '..' end
        if path:match('[^/]+$') == '..' then return path .. '/..' end
        return path:match('^(.*)/[^/]*$') or '.'
    end

    local function base_of(path) return path:match('[^/]+$') end

    -- Folders first, then files, each sorted by name.
    local function list(dir)
        local names, err = coroutine.yield({ 'walk', dir, depth = 1 })
        if not names then return nil, err end

        local sorted = {}
        for _, name in ipairs(names) do
            if name:sub(-1) == '/' then table.insert(sorted, name) end
        end
        for _, name in ipairs(names) do
            if name:sub(-1) ~= '/' then table.insert(sorted, name) end
        end

        return sorted
    end

    local function fill(d, names)
        local buf = d.buf
        buf:replace(table.concat(names, '\n') .. '\n')
        buf:clear(Oil.ns)

        local marks = {}
        for n, name in ipairs(names) do
            local bol = buf:bol(n - 1)
            local folder = name:sub(-1) == '/'
            local path = join(d.dir, (name:gsub('/$', '')))
            table.insert(marks, { from = bol, to = bol + #name, gravity = GRAVITY, data = { path = path, folder = folder, index = n } })
        end
        if #marks > 0 then buf:mark(Oil.ns, marks) end

        d.names, d.stale = names, false
        d.history = History.new(buf, d.sel)
        d.history:mark_saved()
    end

    local function reload(d)
        local names = list(d.dir)
        if names then fill(d, names) end
    end

    local function watch(d)
        local since = coroutine.yield({ 'stat', d.dir })
        while since do
            since = coroutine.yield({ 'changed', d.dir, since = since })
            d.stale = true
            coroutine.yield({ 'post', { kind = 'files' } })
        end
    end

    -- The view of `dir`, made and watched the first time.
    local function view(dir)
        for _, d in ipairs(docs) do
            if d.dir == dir then return d end
        end

        local names, err = list(dir)
        if not names then return nil, err end

        local d = new_doc(File.new(gauchito.buffer('\n')))
        d.dir, d.name = dir, dir .. '/'
        fill(d, names)
        coroutine.yield(coroutine.create(function() watch(d) end))

        return d
    end

    local function enter(dir, name)
        local d, err = view(dir)
        if not d then return fail(err) end

        jumplist.push()
        focus(d)
        if d.stale and not modified(d) then reload(d) end

        for n, shown in ipairs(d.names) do
            if shown == name then
                local pos = d.buf:bol(n - 1)
                set({ range(pos, pos) }, 1)
                align('center')
            end
        end
    end

    -- The entry on line `n`, or nil for a line typed new.
    local function claim(buf, n)
        local bol = buf:bol(n)
        local stop = math.max(line_start(buf, n + 1), bol + 1)
        local best
        for _, m in ipairs(buf:marks_in(Oil.ns, bol, stop)) do
            if m.from >= bol and m.from < stop and (not best or m.data.index > best.data.index) then best = m end
        end
        return best and best.data
    end

    -- Each line with a name, with the entry it holds.
    local function lines(d)
        local buf, out = d.buf, {}
        for n = 0, buf:line_count() - 1 do
            local name = buf:slice(buf:bol(n), buf:eol(n)):match('^%s*(.-)%s*$')
            if name ~= '' then table.insert(out, { name = name, entry = claim(buf, n), line = n + 1 }) end
        end
        return out
    end

    function Oil.remember(values)
        local buf, all = doc.buf, {}
        for i, r in ipairs(doc.sel.ranges) do
            local entries = {}
            local first, last = lines_of(buf, r)
            for n = first, last do
                table.insert(entries, claim(buf, n) or false)
            end
            all[i] = entries
        end
        Oil.origins[values] = all
    end

    -- Pasted lines that were cut or copied from a folder keep their entries.
    function Oil.pasted(values, spans)
        local origins = Oil.origins[values]
        if not origins then return end

        local buf, marks = doc.buf, {}
        for i, s in ipairs(spans) do
            local value = values[i] or values[#values]
            local entries = origins[i] or origins[#origins]
            if value:sub(-1) == '\n' and #entries > 0 then
                local first = buf:line_at(s[1])
                for k = 0, buf:line_at(s[2]) - first - 1 do
                    local entry = entries[k % #entries + 1]
                    if entry then
                        local n = first + k
                        pasted = pasted + 1
                        local data = { path = entry.path, folder = entry.folder, index = PASTED + pasted }
                        table.insert(marks, { from = buf:bol(n), to = buf:eol(n), gravity = GRAVITY, data = data })
                    end
                end
            end
        end
        if #marks > 0 then buf:mark(Oil.ns, marks) end
    end

    function Oil.pending()
        for _, d in ipairs(docs) do
            if d.dir and modified(d) then return true end
        end
        return false
    end

    function Oil.refresh()
        for _, d in ipairs(docs) do
            if d.dir and d.stale and not modified(d) then reload(d) end
        end
    end

    local function valid(name)
        if name:sub(1, 1) == '/' then return false end
        for part in name:gmatch('[^/]+') do
            if part == '.' or part == '..' then return false end
        end
        return true
    end

    -- What the edits of every folder ask for: copies, moves, deletions and new entries.
    local function plan()
        local originals, wanted, order = {}, {}, {}
        local into = {}

        for _, d in ipairs(docs) do
            if d.dir and modified(d) then
                for _, name in ipairs(d.names) do
                    originals[join(d.dir, (name:gsub('/$', '')))] = true
                end
                for _, line in ipairs(lines(d)) do
                    local name = line.name:gsub('/+$', '')
                    if name == '' or not valid(name) then
                        return nil, string.format('%s line %d: not a name: %s', d.name, line.line, line.name)
                    end
                    local path = join(d.dir, name)
                    if wanted[path] then return nil, 'two entries named ' .. path end
                    local folder = line.name:sub(-1) == '/'
                    if line.entry then folder = line.entry.folder end
                    wanted[path] = { entry = line.entry, folder = folder }
                    table.insert(order, path)
                    if line.entry then
                        into[line.entry.path] = into[line.entry.path] or {}
                        table.insert(into[line.entry.path], path)
                    end
                end
            end
        end

        local ops = { copies = {}, moves = {}, deletes = {}, creates = {} }

        local sources = {}
        for path in pairs(originals) do
            table.insert(sources, path)
        end
        for path in pairs(into) do
            if not originals[path] then table.insert(sources, path) end
        end
        table.sort(sources)

        for _, path in ipairs(sources) do
            local targets = into[path] or {}
            local stays = not originals[path]
            for _, target in ipairs(targets) do
                if target == path then stays = true end
            end
            if #targets == 0 then table.insert(ops.deletes, path) end
            for _, target in ipairs(targets) do
                if target ~= path then
                    if stays then
                        table.insert(ops.copies, { from = path, to = target })
                    else
                        table.insert(ops.moves, { from = path, to = target })
                        stays = true
                    end
                end
            end
        end

        for _, path in ipairs(order) do
            if not wanted[path].entry then table.insert(ops.creates, { path = path, folder = wanted[path].folder }) end
        end

        return ops
    end

    local function confirmed(ops)
        local items = {}
        for _, op in ipairs(ops.copies) do
            table.insert(items, { 'copy', op.from .. ' → ' .. op.to })
        end
        for _, op in ipairs(ops.moves) do
            table.insert(items, { 'move', op.from .. ' → ' .. op.to })
        end
        for _, path in ipairs(ops.deletes) do
            table.insert(items, { 'trash', path })
        end
        for _, op in ipairs(ops.creates) do
            table.insert(items, { 'create', op.path .. (op.folder and '/' or '') })
        end
        if #items == 0 then return true end

        pending = { keys = '', info = { title = 'Apply? (y/n)', items = items } }
        local key = next_key()
        pending = nil
        return key.ch == 'y'
    end

    -- A path inside the folder of `to` that nothing uses, to go through on the way to `to`.
    local temps = 0
    local function temporary(to)
        temps = temps + 1
        return join(parent_of(to), TEMP .. os.time() .. '-' .. temps)
    end

    -- Copies and moves go to a temporary name first, so a swap or a name freed by another step
    -- never meets a name still taken.
    local function run(ops)
        local landing = {}

        for _, op in ipairs(ops.copies) do
            local through = temporary(op.to)
            local ok, err = coroutine.yield({ 'copy', op.from, through, parents = true })
            if not ok then return nil, 'copy ' .. op.from .. ': ' .. err end
            table.insert(landing, { from = through, to = op.to })
        end

        for _, op in ipairs(ops.moves) do
            local through = temporary(op.to)
            local ok, err = coroutine.yield({ 'rename', op.from, through, parents = true })
            if not ok then return nil, 'move ' .. op.from .. ': ' .. err end
            table.insert(landing, { from = through, to = op.to })
        end

        for _, path in ipairs(ops.deletes) do
            local out = coroutine.yield({ 'run', 'trash', path })
            if not out or out.code ~= 0 then return nil, 'trash ' .. path .. ': ' .. (out and out.stderr or 'failed') end
        end

        for _, op in ipairs(landing) do
            local ok, err = coroutine.yield({ 'rename', op.from, op.to })
            if not ok then return nil, 'move to ' .. op.to .. ': ' .. err end
        end

        for _, op in ipairs(ops.creates) do
            local ok, err
            if op.folder then
                ok, err = coroutine.yield({ 'mkdir', op.path, parents = true })
            else
                ok, err = coroutine.yield({ 'write', op.path, '', expected = false, parents = true })
            end
            if not ok then return nil, 'create ' .. op.path .. ': ' .. err end
        end

        return true
    end

    local function inside(path, dir) return path == dir or path:sub(1, #dir + 1) == dir .. '/' end

    -- Open files follow their moves, and the ones trashed without unsaved changes close.
    local function follow(ops)
        for _, op in ipairs(ops.moves) do
            for _, d in ipairs(docs) do
                local path = d.file.path
                if path and inside(path, op.from) then
                    d.file.path = op.to .. path:sub(#op.from + 1)
                    d.name = d.file.path
                    Lsp.moved(d)
                end
            end
        end

        local closing = {}
        for _, gone in ipairs(ops.deletes) do
            for _, d in ipairs(docs) do
                if d.file.path and inside(d.file.path, gone) and not modified(d) then table.insert(closing, d) end
            end
        end
        for _, d in ipairs(closing) do
            close_doc(d)
        end
    end

    function Oil.apply()
        local ops, err = plan()
        if not ops then return nil, err end
        if not confirmed(ops) then return nil, 'not applied' end

        local plan = Lsp.files(ops)
        Lsp.will_rename(plan)

        local ok
        ok, err = run(ops)
        if ok then
            follow(ops)
            Lsp.applied(plan, ops)
        end

        for _, d in ipairs(docs) do
            if d.dir then reload(d) end
        end

        if not ok then return nil, err end
        local count = #ops.copies + #ops.moves + #ops.deletes + #ops.creates
        return string.format('applied %d change%s', count, count == 1 and '' or 's')
    end

    -- The entry under the cursor as a path, from its line as it reads now.
    local function under_cursor()
        local buf = doc.buf
        local n = buf:line_at(primary_cursor())
        local name = buf:slice(buf:bol(n), buf:eol(n)):match('^%s*(.-)%s*$')
        if name == '' then return nil end
        local entry = claim(buf, n)
        if entry and not modified(doc) then return entry.path, entry.folder end
        return join(doc.dir, (name:gsub('/+$', ''))), name:sub(-1) == '/'
    end

    local function last_file()
        local last
        for _, d in ipairs(docs) do
            if not d.dir and (not last or d.focused > last.focused) then last = d end
        end
        return last
    end

    function Oil.key(key)
        local name = keymap.name(key)
        if name == 'ret' then
            local path, folder = under_cursor()
            if not path then return true end
            if folder then
                enter(path)
            else
                open_at(path)
            end
            return true
        end
        if name == 'minus' then
            enter(parent_of(doc.dir), base_of(doc.dir) .. '/')
            return true
        end
        if name == '_' then
            enter('.')
            return true
        end
        if name == 'C-c' then
            local last = last_file()
            if last then
                jumplist.push()
                focus(last)
            end
            return true
        end
        return false
    end

    -- From a file, its folder with the cursor on it; from a folder, its parent.
    function Oil.open()
        if doc.dir then return enter(parent_of(doc.dir), base_of(doc.dir) .. '/') end
        local path = doc.file.path
        if not path then return enter('.') end
        enter(path:match('^(.*)/[^/]*$') or '.', base_of(path))
    end
end

command('oil', 'Open the folder of the current file as a buffer', function() Oil.open() end)

-- Helix's buffer_picker: last focused first, filtered by path.
command('buffer_picker', 'Open buffer picker', function()
    local items = {}
    for _, d in ipairs(docs) do
        table.insert(items, { doc = d })
    end
    table.sort(items, function(a, b) return a.doc.focused > b.doc.focused end)
    picker({
        columns = {
            { name = 'id', text = function(item) return tostring(item.doc.id) end },
            {
                name = 'flags',
                text = function(item) return (modified(item.doc) and '+' or '') .. (item.doc == doc and '*' or '') end,
            },
            { name = 'path', text = function(item) return item.doc.name end },
        },
        primary = 3,
        items = items,
        preview = function(item)
            return {
                buf = item.doc.buf,
                tw = item.doc.tw,
                line = item.doc.buf:line_at(cursor(item.doc.buf, item.doc.sel.ranges[item.doc.sel.primary])),
            }
        end,
        accept = function(item)
            jumplist.push()
            focus(item.doc)
        end,
    })
end)

-- Helix's jumplist_picker: newest first, filtered by path; contents are the jump's selected text.
command('jumplist_picker', 'Open jumplist picker', function()
    local items = {}
    for i = #jumplist.list, 1, -1 do
        local j = jumplist.list[i]
        local rs = jumplist.ranges(j)
        local fragments = {}
        for k, r in ipairs(rs) do
            fragments[k] = j.doc.buf:slice(from(r), to(r))
        end
        local line = j.doc.buf:line_at(cursor(j.doc.buf, rs[j.primary]))
        -- A cell shows its first line, as Helix's table does.
        table.insert(items, { jump = j, line = line, contents = table.concat(fragments, ' '):match('^[^\n]*') })
    end
    picker({
        columns = {
            { name = 'id', text = function(item) return tostring(item.jump.doc.id) end },
            { name = 'path', text = function(item) return item.jump.doc.name .. ':' .. (item.line + 1) end },
            { name = 'flags', text = function(item) return item.jump.doc == doc and ' (*)' or '' end },
            { name = 'contents', text = function(item) return item.contents end },
        },
        primary = 2,
        items = items,
        preview = function(item)
            local j = item.jump
            return { buf = j.doc.buf, tw = j.doc.tw, line = item.line }
        end,
        accept = function(item)
            focus(item.jump.doc)
            set(jumplist.ranges(item.jump), item.jump.primary)
        end,
    })
end)

command('changed_file_picker', 'Open changed file picker', function()
    local out = coroutine.yield({ 'run', 'git', 'status', '--porcelain', cwd = cwd })
    if not out or out.code ~= 0 then return fail('No changed files: not a git repository') end
    local items = {}
    for line in out.stdout:gmatch('[^\n]+') do
        local flag, path = line:sub(1, 2), line:sub(4)
        local kind = flag:find('%?') and '+' or flag:find('D') and '-' or '~'
        table.insert(items, { label = kind .. ' ' .. path, path = path })
    end
    picker({
        items = items,
        preview = function(item) return file_preview(item.path) end,
        accept = function(item) open_at(item.path) end,
    })
end)

command('global_search', 'Global search in workspace folder', function()
    picker({
        -- The query is the regex, searched again on every change, like Helix, and the lines show as
        -- the search finds them.
        live = true,
        stream = function(found, regex)
            coroutine.yield({
                'grep',
                cwd,
                regex:find('%u') and regex or '(?i)' .. regex,
                ignore = true,
                exclude = { '.git' },
                skip_binary = true,
                into = found,
            })
        end,
        each = function(lines)
            local items = {}
            for _, l in ipairs(lines) do
                local label = l.path .. ':' .. (l.line + 1) .. ': ' .. l.text:gsub('^%s+', '')
                table.insert(items, { label = label, path = l.path, line = l.line })
            end
            return items
        end,
        preview = function(item) return file_preview(item.path, item.line) end,
        accept = function(item) open_at(item.path, item.line) end,
    })
end)

command('last_picker', 'Open last picker', function()
    if not last_picker then return fail('no last picker') end
    picker(last_picker)
end)

---------------------------------------------------------------------------------------------------
-- Operators. Each changes the selections the target left, and normal mode keeps only cursors after.

local operators = {}

operators.delete = { doc = 'Delete', fn = function() delete(false) end }
operators.change = { doc = 'Change', fn = function() delete(true) end }
operators.surround = {
    doc = 'Surround',
    fn = function()
        local ch = next_char()
        if not ch then return end
        local opener, closer = Surround.delimiters(ch)
        replace_each(function(r) return opener .. fragment(r) .. closer end)
        each(function(r) return range(from(r), from(r)) end)
    end,
}
operators.yank = {
    doc = 'Yank',
    fn = function()
        yank_to('"')
        each(function(r) return range(from(r), from(r)) end)
    end,
}

---------------------------------------------------------------------------------------------------
-- Keymaps. A list of { keys, target }, where a target is an action's name, a motion as
-- { motion = name }, an operator as { operator = name }, an object as { object = 'inside' } or
-- { object = 'around' }, the line under an operator as { line = true }, or a menu.

local menu = keymap.menu

local function M(name) return { motion = name } end
-- The tables that build the keymaps stay in this block: a Lua function holds 200 locals at most,
-- and the rest of the file needs the room.
local keymaps, operator_maps
do
    local function O(name) return { operator = name } end

    local function concat(...)
        local out = {}
        for _, list in ipairs({ ... }) do
            for _, entry in ipairs(list) do
                table.insert(out, entry)
            end
        end
        return out
    end

    local MOTION_KEYS = {
        { 'h', M('left') },
        { 'j', M('down') },
        { 'k', M('up') },
        { 'l', M('right') },
        { 'w', M('next_subword_start') },
        { 'b', M('prev_subword_start') },
        { 'e', M('next_subword_end') },
        { 'W', M('next_word_start') },
        { 'B', M('prev_word_start') },
        { 'E', M('next_word_end') },
        { '/', M('search') },
        { '?', M('rsearch') },
        { '*', M('search_selection') },
        { 'n', M('search_next') },
        { 'N', M('search_prev') },
        { 'f', M('leap') },
    }

    -- Helix's match mode: the bracket that pairs with the cursor's, and the objects to select, which
    -- an operator takes with `i` and `a` straight away.
    local MATCH = menu('Match', {
        { 'm', M('matching_bracket') },
        { 'i', { object = 'inside' } },
        { 'a', { object = 'around' } },
    })

    local GOTO_MOTIONS = {
        { 'g', M('file_start') },
        { 'e', M('file_end') },
        { 'h', M('line_start') },
        { 's', M('first_nonblank') },
        { 'l', M('line_end') },
        { 't', M('window_top') },
        { 'c', M('window_center') },
        { 'b', M('window_bottom') },
        { 'j', M('line_down') },
        { 'k', M('line_up') },
        { '.', M('last_modification') },
        { '|', M('column') },
    }

    local GOTO = menu(
        'Goto',
        concat(GOTO_MOTIONS, {
            { 'f', 'goto_file' },
            { 'd', 'goto_definition' },
            { 'D', 'goto_declaration' },
            { 'y', 'goto_type_definition' },
            { 'i', 'goto_implementation' },
            { 'r', 'goto_reference' },
            { 'a', 'goto_last_accessed_file' },
            { 'm', 'goto_last_modified_file' },
            { 'n', 'goto_next_buffer' },
            { 'p', 'goto_previous_buffer' },
        })
    )

    local OBJECTS = {
        { 'i', { object = 'inside' } },
        { 'a', { object = 'around' } },
    }

    local OPERATORS = {
        { 'd', O('delete') },
        { 'c', O('change') },
        { 'y', O('yank') },
    }

    local VIEW = menu('View', {
        { 't', 'align_view_top' },
        { 'c', 'align_view_center' },
        { 'b', 'align_view_bottom' },
    })

    local SPACE = menu('Space', {
        { 'f', 'file_picker' },
        { 'F', 'file_picker_in_current_buffer_directory' },
        { 'e', 'file_explorer' },
        { 'E', 'file_explorer_in_current_buffer_directory' },
        { 'o', 'oil' },
        { 'b', 'buffer_picker' },
        { 'j', 'jumplist_picker' },
        { 'g', 'changed_file_picker' },
        { "'", 'last_picker' },
        { '/', 'global_search' },
        { '?', 'command_palette' },
        { 'c', 'toggle_comments' },
        { 'C', 'toggle_block_comments' },
        { 'k', 'show_diagnostics' },
        { 'a', 'code_action' },
        { 'r', 'rename_symbol' },
        { 'd', 'diagnostics_picker' },
        { 'D', 'workspace_diagnostics_picker' },
        { 's', 'symbol_picker' },
        { 'S', 'workspace_symbol_picker' },
        { 'y', 'yank_to_clipboard' },
        { 'p', 'paste_clipboard_after' },
        { 'P', 'paste_clipboard_before' },
    })

    -- i and a insert before and after each selection, and I and A at the start and end of its line, so
    -- in normal mode, where a selection is one char, they are Vim's.
    local EVERYWHERE = {
        { 'g', GOTO },
        { 'm', MATCH },
        { 'i', 'insert_mode' },
        { 'a', 'append_mode' },
        { 'I', 'insert_at_line_start' },
        { 'A', 'insert_at_line_end' },
        { 'z', VIEW },
        { 'space', SPACE },
        { ':', 'command_mode' },
        { '%', 'select_all' },
        { 'C-c', 'normal_mode' },
        { 'C-u', 'page_cursor_half_up' },
        { 'C-d', 'page_cursor_half_down' },
        { 'x', 'delete_selection' },
        { '~', 'switch_case' },
        { '>', 'indent' },
        { '<', 'unindent' },
        { 'J', 'join_selections' },
        { '#', 'toggle_comments' },
        { 'C-n', 'add_next_match' },
    }

    local normal = menu(
        'Normal mode',
        concat(MOTION_KEYS, OPERATORS, EVERYWHERE, {
            { 'p', 'paste_after' },
            { 'P', 'paste_before' },
            { 'u', 'undo' },
            { 'U', 'redo' },
            { 'Q', 'record_macro' },
            { 'q', 'replay_macro' },
            { 'o', 'open_below' },
            { 'O', 'open_above' },
            { 'v', 'visual_mode' },
            { 'V', 'visual_line_mode' },
            { 'C', 'add_cursor_below' },
            { 'C-o', 'jump_backward' },
            { 'C-i tab', 'jump_forward' },
            { 'C-z', 'suspend' },
            { 'K', 'hover' },
            { ']', menu('Right bracket', { { 'd', 'goto_next_diag' } }) },
            { '[', menu('Left bracket', { { 'd', 'goto_prev_diag' } }) },
        })
    )

    local visual = menu(
        'Visual mode',
        concat(MOTION_KEYS, OPERATORS, EVERYWHERE, {
            { 'p', 'replace_with_yanked' },
            { 'o', 'flip_selections' },
            { 's', 'select_regex' },
            { 'S', O('surround') },
            { '&', 'align_selections' },
            { 'v', 'visual_mode' },
            { 'V', 'visual_line_mode' },
        })
    )

    -- What an operator waits for: a motion, an object, or what `extra` adds, like its own key again
    -- for the line. After `ys` the line is its text, from the first non-blank to the line break.
    local function pending_map(extra)
        local entries = concat(MOTION_KEYS, OBJECTS, {
            { 'g', menu('Goto', GOTO_MOTIONS) },
            { 'm', menu('Match', { { 'm', M('matching_bracket') } }) },
        }, extra)
        return menu('Operator', entries)
    end

    operator_maps = {
        delete = pending_map({ { 'd', { line = true } }, { 's', 'surround_delete' } }),
        change = pending_map({ { 'c', { line = true } }, { 's', 'surround_change' } }),
        yank = pending_map({ { 'y', { line = true } }, { 's', O('surround') } }),
        surround = pending_map({ { 's', { line = 'text' } } }),
    }

    local insert = menu('Insert mode', {
        { 'C-c', 'normal_mode' },
        { 'C-w', 'delete_word_backward' },
        { 'C-b', 'move_char_back' },
        { 'C-f', 'move_char_forward' },
        { 'A-b', 'move_subword_back' },
        { 'A-f', 'move_subword_forward' },
        { 'A-B', 'move_word_back' },
        { 'A-F', 'move_word_forward' },
        { 'backspace', 'delete_char_backward' },
        { 'ret', 'insert_newline' },
        { 'tab', 'insert_tab' },
    })

    keymaps = { normal = normal, visual = visual, insert = insert }
end

-- Helix lists the keys of an entry in the order of its KeyCode enum: named keys, then chars.
local KEY_ORDER = {
    backspace = 1,
    ret = 2,
    left = 3,
    right = 4,
    up = 5,
    down = 6,
    home = 7,
    ['end'] = 8,
    pageup = 9,
    pagedown = 10,
    tab = 11,
    del = 12,
    insert = 13,
}

local function key_rank(name)
    local base = name:gsub('^[CAS]%-', ''):gsub('^[CAS]%-', '')
    if KEY_ORDER[base] then return KEY_ORDER[base], '' end
    if base == 'space' then
        base = ' '
    elseif base == 'minus' then
        base = '-'
    end
    return 100, base
end

local function describe(target)
    if type(target) == 'string' then return commands[target].doc end
    if target.motion then return motions[target.motion].doc end
    if target.operator then return operators[target.operator].doc end
    if target.object then return 'Select ' .. target.object .. ' object' end
    return 'The line'
end

local function info(node)
    return keymap.info(node, describe, function(names)
        table.sort(names, function(a, b)
            local ra, ca = key_rank(a)
            local rb, cb = key_rank(b)
            if ra ~= rb then return ra < rb end
            return ca < cb
        end)
        return table.concat(names, ', ')
    end)
end

---------------------------------------------------------------------------------------------------
-- Editor commands, by their full names in a popup that filters them, as Zed's command palette.

local dispatch

local function quit_all(force)
    if not force then
        local names = unsaved()
        if #names > 0 then
            return fail(
                string.format(
                    "'quit': %d unsaved buffer%s remaining: [%s]",
                    #names,
                    #names == 1 and '' or 's',
                    table.concat(names, ', ')
                )
            )
        end
    end
    quit = true
end

-- The current buffer, to `path` when given, which becomes its path.
local function write_current(force, path)
    local message, err = write(doc, path, force)
    if not message then
        fail(err)
        return false
    end
    notify(message)
    return true
end

local function write_all(force)
    if Oil.pending() then
        local message, err = Oil.apply()
        if not message then
            fail(err)
            return false
        end
    end
    for _, d in ipairs(docs) do
        if d.file.path and modified(d) then
            local message, err = write(d, nil, force)
            if not message then
                fail(err)
                return false
            end
        end
    end
    return true
end

local EDITOR_COMMANDS = {
    { 'quit', function() quit_all(false) end },
    { 'quit without saving', function() quit_all(true) end },
    { 'write', function() write_current(false) end },
    {
        'format',
        function()
            local ok, err = Lsp.format(doc)
            if not ok then fail(err) end
        end,
    },
    { 'write over changes on disk', function() write_current(true) end },
    {
        'write as',
        function()
            local path = prompt('write as: ', { at = 'center' })
            if path and path ~= '' then write_current(false, path) end
        end,
    },
    {
        'write and quit',
        function()
            if write_current(false) then quit_all(false) end
        end,
    },
    {
        'write over changes on disk and quit',
        function()
            if write_current(true) then quit_all(true) end
        end,
    },
    { 'write all', function() write_all(false) end },
    { 'write all over changes on disk', function() write_all(true) end },
    {
        'write all and quit',
        function()
            if write_all(false) then quit_all(false) end
        end,
    },
    {
        'write all over changes on disk and quit',
        function()
            write_all(true)
            quit_all(true)
        end,
    },
}

command('command_mode', 'Open editor commands', function()
    local items = {}
    for i, c in ipairs(EDITOR_COMMANDS) do
        items[i] = { label = c[1], run = c[2] }
    end
    -- The names that have the chars typed in order, the ones where they start earliest first, and
    -- then in the order of the list. A fuzzy rank ties `w` between `write` and `quit without
    -- saving`, and the quit came first.
    local function search(query)
        local found = {}
        for i, item in ipairs(items) do
            local first, at = nil, 1
            for ch in query:gmatch(utf8.charpattern) do
                local from = at and item.label:find(ch, at, true)
                first = first or from
                at = from and from + #ch
            end
            if at then table.insert(found, { item = item, first = first or 0, i = i }) end
        end
        table.sort(found, function(a, b)
            if a.first ~= b.first then return a.first < b.first end
            return a.i < b.i
        end)
        for i, hit in ipairs(found) do
            found[i] = hit.item
        end
        return found
    end
    picker({ items = items, search = search, popup = true, accept = function(item) item.run() end })
end)

command('suspend', 'Suspend and return to shell', function() coroutine.yield({ 'suspend' }) end)

-- Every action and motion, with the first key that reaches it in this mode.
command('command_palette', 'Open command palette', function()
    local bound = {}

    local function id(target)
        if type(target) == 'string' then return target end
        if target.motion then return 'motion ' .. target.motion end
        return nil
    end

    local function walk(node, prefix)
        for _, entry in ipairs(node.entries) do
            local key = entry[1]:match('%S+')
            local target = entry[2]
            if type(target) == 'table' and target.map then
                walk(target, prefix .. key)
            elseif id(target) and not bound[id(target)] then
                bound[id(target)] = prefix .. key
            end
        end
    end
    walk(keymaps[mode] or keymaps.normal, '')

    local items = {}
    local function add(target, name, doc_text)
        local keys = ''
        if bound[id(target)] then keys = ' (' .. bound[id(target)] .. ')' end
        table.insert(items, { label = name .. keys .. '  ' .. doc_text, target = target })
    end
    for name, c in pairs(commands) do
        add(name, name, c.doc)
    end
    for name, m in pairs(motions) do
        add(M(name), name, m.doc)
    end
    table.sort(items, function(a, b) return a.label < b.label end)

    picker({
        items = items,
        accept = function(item) dispatch(item.target, { count = 1 }, '') end,
    })
end)

command('goto_definition', 'Goto definition', function() Lsp.definition(doc) end)

-- The key that asks for a popup enters the one that is showing, as K does twice in Neovim.
command('hover', 'Show docs for item under cursor', function()
    if Lsp.last then return Lsp.enter(Lsp.last) end
    Lsp.hover(doc)
end)

command('show_diagnostics', 'Show diagnostics under cursor', function()
    if Lsp.last then return Lsp.enter(Lsp.last) end
    Lsp.shown = Lsp.diagnostics_shown(doc, primary_cursor())
    if not Lsp.shown then notify('No diagnostics here') end
end)

command('code_action', 'Perform code action', function()
    local items = Lsp.actions(doc)
    if #items == 0 then return notify('No code actions available') end
    picker({ items = items, popup = true, accept = function(item) item.run() end })
end)

command('rename_symbol', 'Rename symbol', function()
    local name = prompt('rename-to: ', { at = 'cursor' })
    if name and name ~= '' then Lsp.rename(doc, name) end
end)

-- One place is jumped to, and several go to a picker.
function Lsp.pick(items, none)
    if not items then return end
    if #items == 0 then return notify(none) end

    local function go(item)
        if item.location then return Lsp.jump(item) end
        open_at(item.path, item.line)
    end
    if #items == 1 then return go(items[1]) end

    for _, item in ipairs(items) do
        item.path = relative(item.path)
        item.label = item.label or item.path .. ':' .. (item.line + 1)
    end
    picker({
        items = items,
        preview = function(item) return file_preview(item.path, item.line) end,
        accept = go,
    })
end

command('goto_reference', 'Goto references', function() Lsp.pick(Lsp.references(doc), 'No references found') end)

command('goto_declaration', 'Goto declaration', function()
    Lsp.pick(Lsp.locations(doc, 'goto-declaration', 'textDocument/declaration'), 'No declaration found')
end)

command('goto_type_definition', 'Goto type definition', function()
    Lsp.pick(Lsp.locations(doc, 'goto-type-definition', 'textDocument/typeDefinition'), 'No type definition found')
end)

command('goto_implementation', 'Goto implementation', function()
    Lsp.pick(Lsp.locations(doc, 'goto-implementation', 'textDocument/implementation'), 'No implementation found')
end)

command('symbol_picker', 'Open symbol picker', function()
    local items = Lsp.symbols(doc)
    if not items then return end
    if #items == 0 then return notify('No symbols') end

    local d = doc
    for _, item in ipairs(items) do
        item.label = string.rep('  ', item.depth) .. item.kind .. ' ' .. item.name
    end
    picker({
        items = items,
        preview = d.file.path and function(item) return file_preview(d.file.path, item.line) end,
        accept = function(item)
            jumplist.push()
            local pos = d.buf:first_non_ws(d.buf:bol(item.line))
            set({ range(pos, pos) }, 1)
            align('center')
        end,
    })
end)

command('workspace_symbol_picker', 'Open workspace symbol picker', function()
    local d = doc
    picker({
        search = function(query)
            local items = Lsp.workspace_symbols(d, query)
            for _, item in ipairs(items) do
                item.path = relative(item.path)
                item.label = item.kind .. ' ' .. item.name .. '  ' .. item.path
            end
            return items
        end,
        preview = function(item) return file_preview(item.path, item.line) end,
        accept = function(item) open_at(item.path, item.line) end,
    })
end)

command('diagnostics_picker', 'Open diagnostic picker', function() commands.workspace_diagnostics_picker.fn({ only = doc }) end)

command('workspace_diagnostics_picker', 'Open workspace diagnostic picker', function(cx)
    local items = Lsp.diagnostics(cx.only and { cx.only } or docs)
    if #items == 0 then return notify('No diagnostics') end
    for _, item in ipairs(items) do
        local where = cx.only and '' or item.doc.name .. ':'
        item.label = where .. (item.line + 1) .. ': ' .. item.severity .. ': ' .. item.message
    end
    picker({
        items = items,
        accept = function(item)
            jumplist.push()
            focus(item.doc)
            set({ range(item.pos, item.pos) }, 1)
            align('center')
        end,
    })
end)

local function goto_diagnostic(forward)
    local pos = Lsp.next_diagnostic(doc, primary_cursor(), forward)
    if not pos then return notify('No diagnostics') end
    jumplist.push()
    set({ range(pos, pos) }, 1)
    align('center')
    Lsp.shown = Lsp.diagnostics_shown(doc, pos)
end

command('goto_next_diag', 'Goto next diagnostic', function() goto_diagnostic(true) end)

command('goto_prev_diag', 'Goto previous diagnostic', function() goto_diagnostic(false) end)

command('goto_file', 'Goto files/URLs in selections', function()
    local buf = doc.buf
    for _, r in ipairs(doc.sel.ranges) do
        local path = fragment(r)
        if #path <= 1 then
            local c = cursor(buf, r)
            local line, bol = buf:line(buf:line_at(c)), buf:bol(buf:line_at(c))
            for s, word, e in line:gmatch('()([%w_%./~%-]+)()') do
                if bol + s - 1 <= c and c < bol + e - 1 then path = word end
            end
        end
        path = path:gsub('^%s+', ''):gsub('%s+$', '')
        if path ~= '' then open_at(path) end
    end
end)

---------------------------------------------------------------------------------------------------
-- Running keys

local function run(name, cx) commands[name].fn(cx) end

-- Normal mode moves each cursor to where the motion says, visual extends each selection to it.
local function move(name, cx)
    local m = motions[name]
    previous_goals = m.vertical and goals or nil
    goals = nil

    if m.ask and not m.ask(cx) then return end
    if m.jump then jumplist.push() end

    local buf = doc.buf
    local rs, primary = ranges()
    local kept = {}

    for i, r in ipairs(rs) do
        local pos, goal = m.fn(buf, cursor(buf, r), cx, i)
        kept[i] = goal
        if pos then pos = on_text(buf, pos) end
        if pos and mode == 'visual' then
            rs[i] = put_cursor(buf, r, pos, true)
        elseif pos then
            rs[i] = range(pos, pos)
        end
    end

    set(rs, primary)

    if m.vertical then goals = kept end
end

local function select_object(inside)
    local kind = next_char()
    if not kind then return end

    local buf = doc.buf
    each(function(r)
        local s, e = TextObject.select(buf, cursor(buf, r), kind, inside)
        if s then return range(s, e) end
    end)
end

-- Under an operator a word motion takes the word under the cursor and never the blanks after it,
-- so `dw`, `cw`, `yw` and `de` agree, as Vim's `cw` does; from a blank it takes the blanks.
local TO_WORD_END = {
    next_subword_start = 'subword_rest',
    next_subword_end = 'subword_rest',
    next_word_start = 'word_rest',
    next_word_end = 'word_rest',
}

-- The text a target covers from cursor `c`, as a forward range, or nil when it covers nothing.
local function covered(buf, c, target, cx, i)
    if target.line == 'text' then
        local n = buf:line_at(c)
        return range(buf:first_non_ws(buf:bol(n)), buf:eol(n))
    end

    if target.line then
        local first = buf:line_at(c)
        local last = math.min(first + cx.count - 1, last_line(buf))
        return range(buf:bol(first), line_start(buf, last + 1))
    end

    if target.object then
        local s, e = TextObject.select(buf, c, cx.object, target.object == 'inside')
        if not s then return nil end
        return range(s, e)
    end

    local m = motions[target.motion]
    local pos = m.fn(buf, c, cx, i)
    if not pos then return nil end

    local s, e = math.min(c, pos), math.max(c, pos)

    if m.kind == 'linewise' then return range(buf:bol(buf:line_at(s)), line_start(buf, buf:line_at(e) + 1)) end
    if m.kind == 'inclusive' then return range(s, buf:right(e)) end
    if m.kind == 'onto' and pos > c then e = buf:right(e) end

    -- An exclusive motion that lands at the start of a later line stops at the end of the one before.
    local n = buf:line_at(e)
    if e == buf:bol(n) and n > buf:line_at(s) then e = math.max(buf:eol(n - 1), s) end
    if e == s then return nil end

    return range(s, e)
end

-- Reads keys in `map` until they make a target, showing the keys so far and the menu they are in.
local function read_target(map, keys)
    local reader = keymap.reader()

    while true do
        pending = { keys = keys, info = reader.node and reader.node ~= map and info(reader.node) or nil }
        local key = next_key()
        local hit = reader:feed(map, key)

        if hit ~= nil then
            pending = nil
            return hit or nil
        end

        keys = keys .. shown(keymap.name(key))
    end
end

-- In normal mode an operator waits for its target and acts on what it covers from each cursor.
local function operate(name, cx, keys)
    local hit = read_target(operator_maps[name], keys)
    if not hit then return end

    local target = hit.command
    local total = { count = cx.count * hit.count, has_count = cx.has_count or hit.has_count, operator = name }
    previous_goals, goals = nil, nil

    if type(target) == 'string' then return run(target, total) end
    if target.operator then return operate(target.operator, total, keys .. 's') end

    if target.object then
        total.object = next_char()
        if not total.object then return end
    end

    if target.motion then
        local m = motions[target.motion]
        if m.ask and not m.ask(total) then return end
    end

    local buf = doc.buf
    local rs, primary = ranges()
    local out = {}

    for i, r in ipairs(rs) do
        local c = cursor(buf, r)
        local t = target
        local on_word = not Word.is_space(buf:char_class(c, WORD))
        if target.motion and TO_WORD_END[target.motion] and on_word then
            t = M(TO_WORD_END[target.motion])
        end

        local span = covered(buf, c, t, total, i)
        if span then table.insert(out, span) end
    end

    if #out == 0 then return end

    set(out, math.min(primary, #out))
    operators[name].fn(total)
end

function dispatch(target, cx, keys)
    local is_vertical = type(target) == 'table' and target.motion and motions[target.motion].vertical
    if not is_vertical then goals = nil end

    -- An action that changes the text ends visual mode, as in Vim.
    -- In visual line mode whatever takes the selections takes whole lines; a motion and a change of
    -- mode leave them as they are, so the cursor keeps its column.
    local keeps = { visual_mode = true, visual_line_mode = true, normal_mode = true, flip_selections = true }
    local takes = type(target) == 'string' and not keeps[target] or type(target) == 'table' and target.operator
    if mode == 'visual' and visual_line and takes then doc.sel:set(line_ranges(doc.buf, doc.sel.ranges), doc.sel.primary) end

    if type(target) == 'string' then
        local version = doc.buf.version
        run(target, cx)
        if mode == 'visual' and doc.buf.version ~= version then mode = 'normal' end
        return
    end

    if target.motion then return move(target.motion, cx) end
    if target.object then
        select_object(target.object == 'inside')
        mode = 'visual'
        return
    end

    if mode == 'visual' then
        operators[target.operator].fn(cx)
        if mode == 'visual' then mode = 'normal' end
        return
    end

    operate(target.operator, cx, keys)
end

local reader = keymap.reader()

local function handle(key)
    for i = #status, 1, -1 do
        if status[i].error then table.remove(status, i) end
    end
    if doc.dir and mode == 'normal' and Oil.key(key) then return end
    local root = keymaps[mode]
    local keys = ''

    while true do
        local hit = reader:feed(root, key)

        if hit == false then
            pending = nil
            return
        end

        keys = keys .. shown(keymap.name(key))

        if hit then
            pending = nil
            local cx = { count = hit.count, has_count = hit.has_count }
            local ok, err = pcall(dispatch, hit.command, cx, keys)
            if not ok then fail(tostring(err)) end
            return
        end

        pending = { keys = keys, info = reader.node ~= root and info(reader.node) or nil }
        key = next_key()
    end
end

local function handle_insert(key)
    for i = #status, 1, -1 do
        if status[i].error then table.remove(status, i) end
    end
    if completion.key(key) then return end

    local name = keymap.name(key)
    local entry = keymaps.insert.map[name]

    if name == 'C-x' then
        completion.update(true)
        return
    end

    if entry then
        if entry[2] ~= 'insert_newline' and entry[2] ~= 'normal_mode' then doc.indented = false end
        local ok, err = pcall(run, entry[2], { count = 1 })
        if not ok then fail(tostring(err)) end
    elseif key.ch and not key.ctrl and not key.alt then
        doc.indented = false
        local ok, err = pcall(insert_char, key.ch)
        if not ok then fail(tostring(err)) end
    end

    completion.update(false)
end

-- The text on screen cell x, y, or nil off it.
local function pos_on_screen(x, y)
    if picking or prompting or y >= screen.height or x < text_left then return nil end
    local view = doc.view
    local n, k = view:from_top(y)
    return view:byte_at(n, k, math.max(x - text_left - view:rows(n)[k].x, 0))
end

-- The start of the row at screen row y, when x is on the gutter.
local function row_on_gutter(x, y)
    if picking or prompting or y >= screen.height or x >= text_left then return nil end
    local view = doc.view
    local n, k = view:from_top(y)
    return view:byte_at(n, k, 0)
end

-- From handle_mouse_event in helix-term/src/ui/editor.rs: a click puts a cursor, alt adds one and
-- select mode extends; a drag extends the primary; letting go of a drag yanks it to `*`, which a
-- middle click pastes; letting go of a right click on the gutter puts the cursor at the start of
-- that row, where Helix also edits a breakpoint; the wheel scrolls `scroll-lines`.
local mouse_down

local function on_mouse(m)
    if m.action == 'scroll' then
        if m.direction == 'up' or m.direction == 'down' then
            scroll((m.direction == 'up' and -1 or 1) * SCROLL_LINES, false)
        end
        return
    end
    local pos = pos_on_screen(m.x, m.y)
    local rs, primary = ranges()
    if m.button == 'left' and m.action == 'press' and pos then
        if m.alt then
            table.insert(rs, range(pos, pos))
            set(rs, #rs)
        elseif mode == 'visual' then
            set({ put_cursor(doc.buf, rs[primary], pos, true) }, 1)
        else
            set({ range(pos, pos) }, 1)
        end
        mouse_down = doc.sel.ranges[doc.sel.primary]
    elseif m.button == 'left' and m.action == 'drag' and pos then
        rs[primary] = put_cursor(doc.buf, rs[primary], pos, true)
        set(rs, primary)
        if mode == 'normal' then mode = 'visual' end
    elseif m.button == 'left' and m.action == 'release' then
        local r = rs[primary]
        if mouse_down and (r.anchor ~= mouse_down.anchor or r.head ~= mouse_down.head) then
            write_register('*', { fragment(r) })
        end
        mouse_down = nil
    elseif m.button == 'middle' and m.action == 'press' and pos then
        set({ range(pos, pos) }, 1)
        paste({ count = 1 }, true, read_register('*'))
    elseif m.button == 'right' and m.action == 'release' then
        local start = row_on_gutter(m.x, m.y)
        if start then set({ range(start, start) }, 1) end
    end
end

-- As helix.lua's: normal mode pastes before the selections, insert and visual at each cursor, the
-- line breaks as the document's, as its own undo step; visual mode ends.
local function on_paste(text)
    text = text:gsub('\r\n?', '\n'):gsub('\n', doc.newline)
    commit()
    if mode == 'normal' then
        paste({ count = 1 }, true, { text })
    else
        doc.indented = false
        insert_text(function() return text end)
    end
    if mode == 'visual' then mode = 'normal' end
    commit()
end

return function()
    cwd = gauchito.cwd
    cwd_name = cwd:match('[^/]+$') or cwd
    local problem = languages.load()
    if problem then fail(problem) end
    local loaded = 0
    local files = gauchito.argv
    -- `gau --health [language]` prints the table and quits, as `hx --health`: nothing here asked
    -- for a frame, so the terminal was never taken.
    if files[1] == '--health' then
        coroutine.yield({ 'send', gauchito.stdio, table.concat(languages.health(files[2]), '\n') .. '\n' })
        return
    end
    for _, path in ipairs(files) do
        local d, err = open(path)
        if d then
            loaded = loaded + 1
        else
            fail(err)
        end
    end
    if #docs == 0 then new_doc(File.new(gauchito.buffer('\n'))) end
    focus(docs[1])
    jumplist.push()
    jumplist.current = 0
    if #status == 0 and loaded > 0 then notify(string.format('Loaded %d file%s.', loaded, loaded == 1 and '' or 's')) end

    gauchito.mouse(true)
    Git.blame(doc, doc.buf:line_at(primary_cursor()))
    while not quit do
        local event = next_event(true)
        local was = mode
        -- A popup goes with the next key, and stays in `last` for the key that enters it.
        if event.kind == 'key' then Lsp.last, Lsp.shown = Lsp.shown, nil end
        local closes = { q = true, esc = true, ['C-c'] = true }
        if doc.float and event.kind == 'key' and was == 'normal' and not reader.node and closes[keymap.name(event)] then
            Lsp.leave()
        elseif event.kind == 'files' then
            Oil.refresh()
        elseif event.kind == 'mouse' then
            completion.close()
            Lsp.shown = nil
            local ok, err = pcall(on_mouse, event)
            if not ok then fail(tostring(err)) end
        elseif event.kind == 'paste' then
            completion.close()
            local ok, err = pcall(on_paste, event.text)
            if not ok then fail(tostring(err)) end
        elseif was == 'insert' then
            handle_insert(event)
            if mode == 'insert' and event.kind == 'key' then Lsp.signature(doc, event.ch) end
        else
            handle(event)
        end
        if was ~= 'insert' and mode == 'insert' then completion.update(false) end
        if not quit then
            if mode == 'normal' then
                collapse()
            else
                settle()
            end
            if mode ~= 'visual' then visual_line = false end
            if mode ~= 'insert' then commit() end
        end
        Lsp.last = nil
        if mode ~= 'insert' then Lsp.signed = nil end
        if not quit and mode ~= 'insert' and not doc.float then Git.blame(doc, doc.buf:line_at(primary_cursor())) end
    end
    Lsp.stop_all()
end
