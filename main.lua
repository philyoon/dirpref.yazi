--- @since 26.9.1
-- Remembers sort, linemode and show-hidden per folder.
--
-- Prefs belong to the tab, not the folder, so every folder without a saved entry gets the
-- yazi.toml defaults back; otherwise one folder's sort would leak into the next.
--
-- Hooks (from Yazi's source, actors mgr:cd / mgr:sort / mgr:hidden):
--   ind-stash  fires inside `cd` while the old folder is still current: save its prefs.
--   ind-hidden, ind-sort  fire right after, for the new folder: apply its prefs.
--   key-sort, key-hidden  fire when the user changes them by key: save right away.
--   key-quit, key-close  fire before quitting or closing a tab by key: save right away.
-- Linemode has no hook, so a linemode change is saved when leaving the folder or quitting.

local FIELDS = {
	"sort_by",
	"sort_reverse",
	"sort_dir_first",
	"sort_sensitive",
	"sort_translit",
	"linemode",
	"show_hidden",
}

local function store_path()
	local base = os.getenv("XDG_STATE_HOME") or (os.getenv("HOME") .. "/.local/state")
	return base .. "/yazi/dirpref.json"
end

local function defaults()
	local d = {}
	for _, k in ipairs(FIELDS) do
		d[k] = rt.mgr[k]
	end
	return d
end

local function current()
	local p, c = cx.active.pref, {}
	for _, k in ipairs(FIELDS) do
		c[k] = p[k]
	end
	return c
end

local function same(a, b)
	for _, k in ipairs(FIELDS) do
		if a[k] ~= b[k] then
			return false
		end
	end
	return true
end

-- Sync. Compares the current folder's prefs with what it should have; on a difference,
-- updates the in-memory entry and queues the folder for writing.
local function snapshot(st)
	if not st.loaded then
		return
	end
	local cwd = tostring(cx.active.current.cwd)
	local now, def = current(), defaults()
	if same(now, st.prefs[cwd] or def) then
		return
	end
	st.prefs[cwd] = not same(now, def) and now or nil
	st.dirty[cwd] = true
	ui.render() -- the header marker depends on st.prefs
end

local function target(st) return st.prefs[tostring(cx.active.current.cwd)] or defaults() end

local save_current = ya.sync(snapshot)

-- Hands the queued folders over to the writer: { path = entry or false }.
local function take(st)
	local out = {}
	for path in pairs(st.dirty) do
		out[path] = st.prefs[path] or false
	end
	st.dirty = {}
	return out
end

local take_dirty = ya.sync(take)

-- Sets the tab's prefs to t. Emitted actions don't fire key-sort / key-hidden, so this
-- doesn't save anything by itself.
local function apply(t)
	ya.emit("sort", {
		t.sort_by,
		reverse = t.sort_reverse,
		dir_first = t.sort_dir_first,
		sensitive = t.sort_sensitive,
		translit = t.sort_translit,
	})
	ya.emit("hidden", { t.show_hidden and "show" or "hide" })
	ya.emit("linemode", { t.linemode })
end

local set_loaded = ya.sync(function(st, prefs)
	st.prefs, st.loaded = prefs, true
	ui.render()
	apply(target(st)) -- the start folder never got a `cd`
end)

-- Forgets the current folder's entry and puts the defaults back, including any change
-- not saved yet (a linemode change).
local clear_current = ya.sync(function(st)
	local cwd = tostring(cx.active.current.cwd)
	if st.prefs[cwd] then
		st.prefs[cwd] = nil
		st.dirty[cwd] = true
		ui.render()
	end
	apply(defaults())
end)

local function fail(msg) ya.notify { title = "dirpref", content = msg, timeout = 5, level = "error" } end

local function read_file()
	local f = io.open(store_path(), "r")
	if not f then
		return {}
	end
	local s = f:read("*a")
	f:close()
	local t, err = ya.json_decode(s)
	if type(t) ~= "table" then
		fail("Can't parse " .. store_path() .. ": " .. tostring(err))
		return nil
	end
	return t
end

-- Re-reads the file before writing so entries saved by another Yazi window survive.
-- Runs in both contexts: as a plugin job, and inside the key-quit / key-close hooks.
local function write(changes)
	if next(changes) == nil then
		return
	end
	local all = read_file()
	if not all then
		return -- Unparsable file: leave it alone rather than overwrite the user's data.
	end
	for path, entry in pairs(changes) do
		all[path] = entry or nil
	end

	-- On failure the changes stay in memory for this session but are not retried.
	local path = store_path()
	local s, err = ya.json_encode(all)
	local ok, f, tmp
	if s then
		tmp = path .. ".tmp"
		f, err = io.open(tmp, "w")
	end
	if f then
		ok, err = f:write(s)
		f:close()
		if ok then
			ok, err = os.rename(tmp, path)
		end
	end
	if not (f and ok) then
		fail("Can't save " .. path .. ": " .. tostring(err))
	end
end

local function flush() write(take_dirty()) end

local function setup(st)
	st.prefs, st.dirty, st.loaded, st.entering = {}, {}, false, false

	ps.sub("ind-stash", function(body)
		snapshot(st)
		if next(st.dirty) then
			ya.emit("plugin", { "dirpref", "flush" })
		end
		st.entering = true
		return body
	end)

	-- ind-hidden and ind-sort also fire on every file change (mgr:update_files), so they
	-- only apply prefs during a `cd`, or they would undo a change not saved yet.
	ps.sub("ind-hidden", function(body)
		if st.entering and st.loaded then
			body.state = target(st).show_hidden and "show" or "hide"
		end
		return body
	end)

	ps.sub("ind-sort", function(body)
		if not st.entering then
			return body
		end
		st.entering = false
		if not st.loaded then
			return body
		end
		local t = target(st)
		body.by, body.reverse, body.dir_first = t.sort_by, t.sort_reverse, t.sort_dir_first
		body.sensitive, body.translit = t.sort_sensitive, t.sort_translit
		ya.emit("linemode", { t.linemode })
		return body
	end)

	-- Fired before the change is applied; the job runs after it, so it sees the new prefs.
	local function save_after(body)
		ya.emit("plugin", { "dirpref", "save" })
		return body
	end
	ps.sub("key-sort", save_after)
	ps.sub("key-hidden", save_after)

	-- Catches a linemode change not saved yet. Writes here, not in a plugin job: quitting
	-- shuts plugins down before a queued job would run.
	-- An error in a hook cancels the action, which would leave `q` doing nothing, so any
	-- failure is reported and the quit or close always goes through.
	local function save_now(body)
		local ok, err = pcall(function()
			snapshot(st)
			write(take(st))
		end)
		if not ok then
			fail("Couldn't save before quitting: " .. tostring(err))
		end
		return body
	end
	ps.sub("key-quit", save_now)
	ps.sub("key-close", save_now)

	-- "[pref]" after the path while the folder has its own entry, so a folder that sorts
	-- differently from the rest says why.
	Header:children_add(function(self)
		return st.prefs[tostring(self._current.cwd)] and ui.Span(" [pref]"):style(th.mgr.cwd) or ""
	end, 1100, Header.LEFT)

	ya.emit("plugin", { "dirpref", "load" })
end

local function entry(_, job)
	local action = job.args[1]
	-- Yazi drops errors raised in a plugin job without showing them, so surface them here.
	local ok, err = pcall(function()
		if action == "load" then
			-- Made here because write() also runs in hooks, where async fs calls can't.
			-- A failure shows up later as "Can't save".
			fs.create("dir_all", Url(store_path()).parent)
			set_loaded(read_file() or {})
		elseif action == "save" then
			save_current()
			flush()
		elseif action == "flush" then
			flush()
		elseif action == "clear" then
			clear_current()
			flush()
		end
	end)
	if not ok then
		fail(tostring(action) .. " failed: " .. tostring(err))
	end
end

return { setup = setup, entry = entry }
