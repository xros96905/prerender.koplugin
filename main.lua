--[[--
Pre-render books: batch-builds crengine (cr3cache) caches so that the first
opening of big EPUBs becomes as fast as later openings.

How: each queued book is opened with the real ReaderUI (so the rendering hash
matches the user's settings exactly), and closed once ReaderReady fires
(crengine writes its cache on close). Then the next book is opened.

State lives in G_reader_settings ("prerender_state") because plugin instances
are recreated on every FileManager <-> ReaderUI switch.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local DocSettings = require("docsettings")
local DocumentRegistry = require("document/documentregistry")
local Font = require("ui/font")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local PluginShare = require("pluginshare")
local Size = require("ui/size")
local TextViewer = require("ui/widget/textviewer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local Screen = Device.screen
local _ = require("gettext")
local T = require("ffi/util").template

local STATE_KEY = "prerender_state"
local DEFAULT_CACHE_MB = 64       -- KOReader's built-in default (credocument.lua)
local MIN_RECOMMENDED_CACHE_MB = 1024
local SUGGESTED_CACHE_MB = 2048
local CACHED_KEY = "prerender_cached" -- our own record: book path -> { cache, size, mtime }
local MIN_BATTERY = 15

-- Module-level: survives plugin re-instantiation, but not a KOReader restart.
-- Lets us tell "run in progress in this process" from "run interrupted".
local running_in_this_process = false
-- Text painted under crengine's load/render/save progress bar during a run.
local progress_label = nil
local progress_label_last = nil
local progress_hook_installed = false
-- Whether we currently hold the screensaver/suspend off.
local awake_held = false
-- Whether this process already released a possibly stale sleep lock.
local sleep_lock_checked = false

local Prerender = WidgetContainer:extend{
    name = "prerender",
    is_doc_only = false,
}

-- ---------------------------------------------------------------- helpers --

local function getState()
    return G_reader_settings:readSetting(STATE_KEY)
end

local function saveState(state)
    if state then
        G_reader_settings:saveSetting(STATE_KEY, state)
    else
        G_reader_settings:delSetting(STATE_KEY)
    end
    G_reader_settings:flush()
end

local function getCacheLimitMB()
    return G_reader_settings:readSetting("cre_disk_cache_max_size") or DEFAULT_CACHE_MB
end

-- Mirrors the bundled KeepAlive plugin. On Kindle, PluginShare.keepalive must
-- be set while powerd's screensaver is disabled: otherwise AutoSuspend keeps
-- resetting powerd's t1 timeout, which misbehaves (see autosuspend.koplugin).
-- force: send the release to powerd even if we don't think we hold it.
local function keepAwake(on, force)
    on = on and true or false
    if on == awake_held and not force then return end
    awake_held = on
    PluginShare.pause_auto_suspend = on
    PluginShare.keepalive = on
    if Device:isKindle() then
        os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver " .. (on and "1" or "0"))
    end
end

-- Shows an InfoMessage-like widget centred in the top third of the screen,
-- clear of the centred "Opening file…" panels, but below the progress label.
local function showInTopThird(widget)
    local movable = widget.movable
    if movable then
        local sh = Screen:getHeight()
        local box_h = movable:getSize().h
        local min_top = 2 * Size.margin.small + Size.line.progress + Screen:scaleBySize(40)
        local top = math.max(min_top, math.floor(sh / 6 - box_h / 2))
        local offset_y = top - math.floor((sh - box_h) / 2)
        if offset_y < 0 then
            movable:setMovedOffset{ x = 0, y = offset_y }
        end
    end
    UIManager:show(widget)
end

local function basename(path)
    return path:match("([^/]+)$") or path
end

local function fileSize(path)
    return path and lfs.attributes(path, "size") or nil
end

local function isCrengineBook(path)
    if not DocumentRegistry:hasProvider(path) then return false end
    local provider = DocumentRegistry:getProvider(path)
    return provider and provider.provider == "crengine"
end

-- Path of an existing cache file for this book, or nil.
-- Checks our own record first (books we pre-rendered and then left "unopened"
-- have no sidecar), then the book's sidecar metadata.
local function getExistingCache(path)
    local attr = lfs.attributes(path)
    if not attr then return nil end
    local records = G_reader_settings:readSetting(CACHED_KEY)
    local rec = records and records[path]
    if rec then
        -- Size and mtime must match: a replaced file (e.g. a novel updated
        -- with new chapters) gets a different cache.
        if rec.size == attr.size and rec.mtime == attr.modification
                and rec.cache and lfs.attributes(rec.cache, "mode") == "file" then
            return rec.cache
        end
        records[path] = nil
    end
    if not DocSettings:hasSidecarFile(path) then return nil end
    local ok, ds = pcall(DocSettings.open, DocSettings, path)
    if not ok or not ds then return nil end
    local cache = ds:readSetting("cache_file_path")
    local cache_mtime = cache and lfs.attributes(cache, "modification")
    if cache_mtime and cache_mtime >= attr.modification then
        return cache
    end
    return nil
end

local function titleOf(path)
    local name = path:match("([^/]+)$") or path
    return (name:gsub("%.[^.]+$", ""))
end

-- Paints progress_label just below crengine's progress bar. Like the bar
-- itself, this goes straight to the screen: the UI loop is blocked while a
-- book loads, renders or saves its cache.
local function paintProgressLabel(rolling, percent)
    local text
    if rolling.ui.document and rolling.ui.document.been_rendered then
        text = progress_label .. " – " .. _("saving cache")
    else
        text = string.format("%s (%d%%)", progress_label, math.floor(percent * 100))
    end
    if text == progress_label_last then return end
    progress_label_last = text
    local y = Size.margin.small
    if rolling.ui.document and rolling.ui.document.been_rendered and rolling.current_header_height then
        y = y + rolling.current_header_height
    end
    y = y + Size.line.progress + Size.margin.small
    local w = Screen:getWidth()
    local tw = TextWidget:new{
        text = text,
        face = Font:getFace("x_smallinfofont"),
        max_width = w - 2 * Size.padding.default,
    }
    local h = tw:getSize().h
    Screen.bb:paintRect(0, y, w, h, Blitbuffer.COLOR_WHITE)
    tw:paintTo(Screen.bb, Size.padding.default, y)
    Screen:refreshUI(0, y, w, h)
    tw:free()
end

-- Wraps ReaderRolling.showEngineProgress (class-level, once per process).
-- Outside a run it only calls the original.
local function installProgressHook()
    if progress_hook_installed then return end
    local ok, ReaderRolling = pcall(require, "apps/reader/modules/readerrolling")
    if not ok or type(ReaderRolling.showEngineProgress) ~= "function" then return end
    local orig = ReaderRolling.showEngineProgress
    ReaderRolling.showEngineProgress = function(rolling, percent)
        local before = rolling.engine_progress_update_not_before
        orig(rolling, percent)
        if not (running_in_this_process and progress_label and percent) then return end
        if not rolling.engine_progress_widget then return end -- bar not shown (yet)
        if rolling.engine_progress_update_not_before == before then return end -- throttled, nothing painted
        local painted, err = pcall(paintProgressLabel, rolling, percent)
        if not painted then logger.warn("Prerender: progress label failed:", err) end
    end
    progress_hook_installed = true
end

-- Books never opened here, but with an entry in the metadata archive, make
-- ReaderUI show a blocking "restore metadata?" dialog: skip them.
local function wouldPromptArchiveRestore(path)
    if DocSettings:hasSidecarFile(path) then return false end
    if not G_reader_settings:readSetting("document_metadata_arc_folder") then return false end
    local md5 = util.partialMD5(path)
    return DocSettings.getSettingsArcFile(md5, true) and true or false
end

local function collectBooks(folder, recursive, out)
    out = out or {}
    local ok, iter, dir_obj = pcall(lfs.dir, folder)
    if not ok then return out end
    local entries = {}
    for name in iter, dir_obj do
        if name ~= "." and name ~= ".." and name:sub(1, 1) ~= "." then
            table.insert(entries, name)
        end
    end
    table.sort(entries, function(a, b) return a:lower() < b:lower() end)
    for _, name in ipairs(entries) do
        local path = folder .. "/" .. name
        local mode = lfs.attributes(path, "mode")
        if mode == "file" then
            if isCrengineBook(path) then table.insert(out, path) end
        elseif mode == "directory" and recursive and not name:match("%.sdr$") then
            collectBooks(path, recursive, out)
        end
    end
    return out
end

local function formatDuration(secs)
    secs = math.floor(secs or 0)
    if secs >= 60 then
        return string.format("%dm%02ds", math.floor(secs / 60), secs % 60)
    end
    return string.format("%ds", secs)
end

local function formatMB(bytes)
    return string.format("%.1f MB", (bytes or 0) / 1024 / 1024)
end

local function cacheDirSize()
    local dir = DataStorage:getDataDir() .. "/cache/cr3cache"
    local total = 0
    local ok, iter, dir_obj = pcall(lfs.dir, dir)
    if not ok then return 0 end
    for name in iter, dir_obj do
        local size = lfs.attributes(dir .. "/" .. name, "size")
        if size and name ~= "." and name ~= ".." then total = total + size end
    end
    return total
end

-- --------------------------------------------------------------- lifecycle --

function Prerender:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    local state = getState()
    if not sleep_lock_checked and not running_in_this_process then
        -- Release a lock left behind by a crash or an older version of this plugin.
        sleep_lock_checked = true
        keepAwake(false, true)
    end
    if not state then return end
    -- Let the current view (and Simple UI's home screen) settle first.
    UIManager:scheduleIn(1, function() self:checkState() end)
end

function Prerender:onDispatcherRegisterActions()
    Dispatcher:registerAction("prerender_current_folder", {
        category = "none", event = "PrerenderCurrentFolder",
        title = _("Pre-render books in current folder"), general = true,
    })
    Dispatcher:registerAction("prerender_stop", {
        category = "none", event = "PrerenderStop",
        title = _("Stop pre-rendering"), general = true,
    })
    Dispatcher:registerAction("prerender_restore_sleep", {
        category = "none", event = "PrerenderRestoreSleep",
        title = _("Restore sleep settings (pre-render)"), general = true,
    })
end

function Prerender:isReader()
    return self.ui.document ~= nil
end

function Prerender:getCurrentFolder()
    if self.ui.document and self.ui.document.file then
        return self.ui.document.file:match("(.*)/") or "/"
    end
    if self.ui.file_chooser and self.ui.file_chooser.path then
        return self.ui.file_chooser.path
    end
    return G_reader_settings:readSetting("lastdir") or G_reader_settings:readSetting("home_dir")
end

-- Called (scheduled) from init whenever a run state exists.
function Prerender:checkState()
    local state = getState()
    if not state then return end

    if state.pending_start and not running_in_this_process then
        -- We restarted to apply the bigger cache limit: start now.
        state.pending_start = nil
        saveState(state)
        self:startRun(state)
        return
    end

    if not running_in_this_process then
        -- KOReader was restarted (or crashed) in the middle of a run.
        keepAwake(false, true) -- the lock may have survived the crash; Resume sets it again
        if state.current then
            self:recordResult(state, state.current, false, _("interrupted (crash or restart)"))
            state.current = nil
            saveState(state)
        end
        if #state.queue == 0 then
            self:finishRun()
            return
        end
        UIManager:show(ConfirmBox:new{
            text = T(_("A pre-rendering run was interrupted.\n%1 book(s) remaining.\n\nResume?"), #state.queue),
            ok_text = _("Resume"),
            cancel_text = _("Discard"),
            ok_callback = function() self:startRun(getState()) end,
            cancel_callback = function() self:finishRun() end,
        })
        return
    end

    -- Running in this process.
    if self:isReader() then
        -- Handled by onReaderReady (for the book being pre-rendered).
        return
    end
    -- We are in the file manager while a run is active.
    if state.current then
        -- The book failed to open (ReaderUI fell back to the file manager).
        self:recordResult(state, state.current, false, _("failed to open"))
        state.current = nil
        saveState(state)
        UIManager:scheduleIn(1, function() self:openNext() end)
    elseif #state.queue == 0 then
        self:finishRun()
    else
        -- User left the reader mid-run.
        UIManager:show(ConfirmBox:new{
            text = T(_("Pre-rendering paused.\n%1 book(s) remaining.\n\nContinue?"), #state.queue),
            ok_text = _("Continue"),
            cancel_text = _("Stop"),
            ok_callback = function() self:openNext() end,
            cancel_callback = function() self:finishRun() end,
        })
    end
end

function Prerender:recordResult(state, file, ok, note, secs)
    table.insert(state.done, { file = file, ok = ok, note = note, secs = secs })
end

function Prerender:onReaderReady()
    if not running_in_this_process then return end
    local state = getState()
    if not state or not state.current then return end
    local file = self.ui.document and self.ui.document.file
    if file ~= state.current then return end

    local secs = os.time() - (state.current_start or os.time())
    self:recordResult(state, file, true, nil, secs)
    state.current = nil
    saveState(state)

    local text = T(_("Pre-rendered %1/%2 in %3:\n%4\n\n%5 remaining."),
        #state.done, state.total, formatDuration(secs), titleOf(file), #state.queue)
    local ui = self.ui
    local ReaderUI = require("apps/reader/readerui")
    -- We are still inside ReaderUI:init here: the reader gets shown right
    -- after, and would cover a message shown now. So show it a bit later.
    UIManager:scheduleIn(0.5, function()
        if ReaderUI.instance ~= ui then return end
        showInTopThird(InfoMessage:new{ text = text, timeout = 2 })
    end)
    -- Then close this book (its cache gets written) and open the next one.
    UIManager:scheduleIn(2.5, function()
        if ReaderUI.instance ~= ui then return end -- user navigated away
        local st = getState()
        if not st then return end
        if #st.queue == 0 then
            ui:onHome() -- FileManager instance will call finishRun via checkState
        else
            self:openNext()
        end
    end)
end

-- ------------------------------------------------------------------- run --

function Prerender:buildQueue(folder)
    local recursive = G_reader_settings:isTrue("prerender_recursive")
    local skip_cached = G_reader_settings:nilOrTrue("prerender_skip_cached")
    local queue, skipped_cached, skipped_archive = {}, 0, 0
    local current_doc = self.ui.document and self.ui.document.file
    for _, path in ipairs(collectBooks(folder, recursive)) do
        if path == current_doc then
            -- Already open: its cache gets saved when it is closed anyway.
            skipped_cached = skipped_cached + 1
        elseif skip_cached and getExistingCache(path) then
            skipped_cached = skipped_cached + 1
        elseif wouldPromptArchiveRestore(path) then
            skipped_archive = skipped_archive + 1
        else
            table.insert(queue, path)
        end
    end
    return queue, skipped_cached, skipped_archive
end

function Prerender:onPrerenderCurrentFolder()
    local folder = self:getCurrentFolder()
    if folder then self:prepareRun(folder) end
    return true
end

function Prerender:prepareRun(folder)
    if getState() then
        UIManager:show(InfoMessage:new{ text = _("A pre-rendering run is already in progress. Stop it first.") })
        return
    end
    local queue, skipped_cached, skipped_archive = self:buildQueue(folder)
    local skipped_txt = ""
    if skipped_cached > 0 then
        skipped_txt = skipped_txt .. "\n" .. T(_("Already cached (skipped): %1"), skipped_cached)
    end
    if skipped_archive > 0 then
        skipped_txt = skipped_txt .. "\n" .. T(_("Have archived metadata, open them manually: %1"), skipped_archive)
    end
    if #queue == 0 then
        UIManager:show(InfoMessage:new{
            text = T(_("Nothing to pre-render in:\n%1"), folder) .. "\n" .. skipped_txt,
        })
        return
    end

    local state = {
        queue = queue,
        total = #queue,
        done = {},
        folder = folder,
        lastfile = G_reader_settings:readSetting("lastfile"),
        -- Per book, what opening it will change, so finishRun can put it back:
        -- file times (sorting by last read date uses the access time) and
        -- the History entry's time (false: not in History).
        snap = {},
        no_sidecar = {}, -- books never opened before: can be left "unopened" afterwards
    }
    local ReadHistory = require("readhistory")
    for _, path in ipairs(queue) do
        local attr = lfs.attributes(path) or {}
        local idx = ReadHistory:getIndexByFile(path)
        state.snap[path] = {
            atime = attr.access,
            mtime = attr.modification,
            hist_time = idx and ReadHistory.hist[idx].time or false,
        }
        if not DocSettings:hasSidecarFile(path) then
            state.no_sidecar[path] = true
        end
    end

    local limit = getCacheLimitMB()
    if limit < MIN_RECOMMENDED_CACHE_MB then
        UIManager:show(ConfirmBox:new{
            text = T(_("%1 book(s) to pre-render.%2\n\nThe crengine cache limit is only %3 MB: older caches would be deleted to make room for new ones, so pre-rendering many big books would be wasted.\n\nRaise the limit to %4 MB and restart KOReader? Pre-rendering will start automatically after the restart."),
                #queue, skipped_txt, limit, SUGGESTED_CACHE_MB),
            ok_text = _("Raise & restart"),
            ok_callback = function()
                G_reader_settings:saveSetting("cre_disk_cache_max_size", SUGGESTED_CACHE_MB)
                state.pending_start = true
                saveState(state)
                UIManager:askForRestart(_("Restarting KOReader to apply the new cache limit…"))
            end,
        })
        return
    end

    UIManager:show(ConfirmBox:new{
        text = T(_("Pre-render %1 book(s) in:\n%2\n%3\n\nEach book is opened and closed in turn. Keep the device in the orientation you read in. You can leave it alone; it will stay awake until done."),
            #queue, folder, skipped_txt),
        ok_text = _("Start"),
        ok_callback = function()
            saveState(state)
            self:startRun(state)
        end,
    })
end

function Prerender:startRun(state)
    if not state then return end
    running_in_this_process = true
    installProgressHook()
    self:openNext()
end

function Prerender:openNext()
    local state = getState()
    if not state then return end
    if #state.queue == 0 then
        self:finishRun()
        return
    end
    local powerd = Device:getPowerDevice()
    local capacity = powerd and powerd:getCapacity()
    if capacity and capacity > 0 and capacity < MIN_BATTERY and not powerd:isCharging() then
        keepAwake(false)
        UIManager:show(ConfirmBox:new{
            text = T(_("Pre-rendering paused: battery is at %1%.\n%2 book(s) remaining.\n\nPlug in the charger, then continue."),
                capacity, #state.queue),
            ok_text = _("Continue"),
            cancel_text = _("Stop"),
            ok_callback = function() self:openNext() end,
            cancel_callback = function() self:finishRun() end,
        })
        return
    end
    keepAwake(true)
    local next_file = table.remove(state.queue, 1)
    state.current = next_file
    state.current_start = os.time()
    saveState(state)
    local label = T(_("Pre-rendering %1/%2: %3"), #state.done + 1, state.total, titleOf(next_file))
    local ReaderUI = require("apps/reader/readerui")
    if self:isReader() and ReaderUI.instance == self.ui then
        -- This closes the current book right away (its cache is saved under
        -- the old label); the next one is loaded on the next UI tick.
        self.ui:switchDocument(next_file)
    else
        ReaderUI:showReader(next_file)
    end
    progress_label = label
    progress_label_last = nil
end

function Prerender:finishRun()
    local state = getState()
    running_in_this_process = false
    progress_label = nil
    progress_label_last = nil
    keepAwake(false)
    saveState(nil)
    if not state then return end

    -- Remember which cache belongs to which book (the sidecar may get purged below).
    local records = G_reader_settings:readSetting(CACHED_KEY, {})
    for _, item in ipairs(state.done) do
        if item.ok then
            item.cache = getExistingCache(item.file)
            local attr = item.cache and lfs.attributes(item.file)
            if attr then
                records[item.file] = { cache = item.cache, size = attr.size, mtime = attr.modification }
            end
        end
    end
    for path, rec in pairs(records) do -- drop entries whose book or cache is gone
        if not lfs.attributes(path, "mode") or not (rec.cache and lfs.attributes(rec.cache, "mode")) then
            records[path] = nil
        end
    end

    -- Leave never-opened books looking unopened: remove the sidecar metadata
    -- (status "reading", 0%) that opening them created. crengine finds its
    -- cache from the file name and CRC, not from the sidecar.
    if G_reader_settings:nilOrTrue("prerender_keep_unopened") then
        local ReaderUI = require("apps/reader/readerui")
        local open_file = ReaderUI.instance and ReaderUI.instance.document and ReaderUI.instance.document.file
        local BookList = require("ui/widget/booklist")
        for _, item in ipairs(state.done) do
            if item.ok and item.cache and item.file ~= open_file
                    and state.no_sidecar and state.no_sidecar[item.file] then
                local ok, err = pcall(function()
                    DocSettings:open(item.file):purge()
                    BookList.resetBookInfoCache(item.file)
                end)
                if not ok then logger.warn("Prerender: could not purge sidecar of", item.file, err) end
            end
        end
    end

    G_reader_settings:flush() -- persist the cache records

    self:restoreFootprint(state)

    local ok_count, lines = 0, {}
    for _, item in ipairs(state.done) do
        local cache = item.cache
        if item.ok and cache then
            ok_count = ok_count + 1
            table.insert(lines, T("✓ %1 (%2, cache %3)", basename(item.file),
                formatDuration(item.secs), formatMB(fileSize(cache))))
        elseif item.ok then
            table.insert(lines, T(_("? %1: opened, but no cache file found"), basename(item.file)))
        else
            table.insert(lines, T("✗ %1: %2", basename(item.file), item.note or _("failed")))
        end
    end
    logger.info("Prerender: finished", ok_count, "of", state.total)
    -- Problems first, so they're not buried under a long list of successes.
    table.sort(lines, function(a, b)
        local a_ok, b_ok = a:sub(1, 3) == "✓", b:sub(1, 3) == "✓"
        if a_ok ~= b_ok then return b_ok end
        return a < b
    end)
    UIManager:show(TextViewer:new{
        title = T(_("Pre-rendering finished: %1/%2 cached"), ok_count, state.total),
        text = T(_("Total cache size: %1 (limit %2 MB)"), formatMB(cacheDirSize()), getCacheLimitMB())
            .. "\n\n" .. table.concat(lines, "\n"),
    })
end

-- Undo what opening the books changed outside their cache: History entries
-- and times, "last read" access times (file browser and collections sorting),
-- and lastfile.
function Prerender:restoreFootprint(state)
    local ReaderUI = require("apps/reader/readerui")
    local open_file = ReaderUI.instance and ReaderUI.instance.document and ReaderUI.instance.document.file
    local files = {}
    for _, item in ipairs(state.done) do
        if item.file ~= open_file then table.insert(files, item.file) end
    end

    if G_reader_settings:nilOrTrue("prerender_clean_history") then
        local ReadHistory = require("readhistory")
        local changed = false
        for _, file in ipairs(files) do
            local snap = state.snap and state.snap[file]
            local idx = ReadHistory:getIndexByFile(file)
            if snap then
                if idx and snap.hist_time == false then
                    ReadHistory:removeItem(ReadHistory.hist[idx], idx, true)
                    changed = true
                elseif idx and snap.hist_time then
                    ReadHistory.hist[idx].time = snap.hist_time
                    changed = true
                end
            elseif idx and state.new_in_history and state.new_in_history[file] then
                -- state from an older version of this plugin
                ReadHistory:removeItem(ReadHistory.hist[idx], idx, true)
                changed = true
            end
        end
        if changed then
            table.sort(ReadHistory.hist, function(a, b)
                if a.time ~= b.time then return a.time > b.time end
                return a.file < b.file
            end)
            ReadHistory:updateDateTimeString()
            ReadHistory:_flush()
        end
        if state.lastfile then
            G_reader_settings:saveSetting("lastfile", state.lastfile)
        end
        G_reader_settings:flush()
    end

    -- Last, as the steps above may touch the files.
    local ok_coll, ReadCollection = pcall(require, "readcollection")
    for _, file in ipairs(files) do
        local snap = state.snap and state.snap[file]
        if snap and snap.atime and snap.mtime and lfs.attributes(file, "mode") == "file" then
            lfs.touch(file, snap.atime, snap.mtime)
            if ok_coll and ReadCollection.coll then
                local real = require("ffi/util").realpath(file) or file
                for _, coll in pairs(ReadCollection.coll) do
                    if coll[real] and coll[real].attr then
                        coll[real].attr.access = snap.atime
                    end
                end
            end
        end
    end
    -- The file browser listed the books with their new access times: re-list.
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance and FileManager.instance.file_chooser then
        FileManager.instance.file_chooser:refreshPath()
    end
end

function Prerender:onPrerenderRestoreSleep()
    if getState() and running_in_this_process then
        UIManager:show(InfoMessage:new{ text = _("A pre-rendering run is in progress. Stop it first."), timeout = 3 })
        return true
    end
    keepAwake(false, true)
    UIManager:show(InfoMessage:new{ text = _("Sleep and screensaver settings restored."), timeout = 2 })
    return true
end

function Prerender:onPrerenderStop()
    if getState() then
        local state = getState()
        state.queue = {}
        state.current = nil
        saveState(state)
        self:finishRun()
    else
        UIManager:show(InfoMessage:new{ text = _("No pre-rendering run in progress."), timeout = 2 })
    end
    return true
end

-- ------------------------------------------------------------------ menu --

function Prerender:addToMainMenu(menu_items)
    menu_items.prerender = {
        text = _("Pre-render books"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Pre-render books in current folder"),
                enabled_func = function() return getState() == nil end,
                callback = function() self:onPrerenderCurrentFolder() end,
            },
            {
                text = _("Choose folder to pre-render…"),
                enabled_func = function() return getState() == nil end,
                callback = function(touchmenu_instance)
                    local PathChooser = require("ui/widget/pathchooser")
                    UIManager:show(PathChooser:new{
                        select_directory = true,
                        select_file = false,
                        show_files = true,
                        path = self:getCurrentFolder(),
                        onConfirm = function(path)
                            if touchmenu_instance then touchmenu_instance:closeMenu() end
                            self:prepareRun(path)
                        end,
                    })
                end,
            },
            {
                text = _("Stop pre-rendering"),
                enabled_func = function() return getState() ~= nil end,
                callback = function() self:onPrerenderStop() end,
            },
            {
                text = _("Restore sleep settings"),
                help_text = _("Lets the device sleep and show the screensaver again, if a pre-rendering run left them disabled (e.g. after a crash)."),
                enabled_func = function() return not (getState() and running_in_this_process) end,
                callback = function() self:onPrerenderRestoreSleep() end,
                separator = true,
            },
            {
                text = _("Include subfolders"),
                checked_func = function() return G_reader_settings:isTrue("prerender_recursive") end,
                callback = function() G_reader_settings:flipNilOrFalse("prerender_recursive") end,
            },
            {
                text = _("Skip books that already have a cache"),
                checked_func = function() return G_reader_settings:nilOrTrue("prerender_skip_cached") end,
                callback = function() G_reader_settings:flipNilOrTrue("prerender_skip_cached") end,
            },
            {
                text = _("Keep pre-rendered books marked as unopened"),
                checked_func = function() return G_reader_settings:nilOrTrue("prerender_keep_unopened") end,
                callback = function() G_reader_settings:flipNilOrTrue("prerender_keep_unopened") end,
            },
            {
                text = _("Remove pre-rendered books from History"),
                checked_func = function() return G_reader_settings:nilOrTrue("prerender_clean_history") end,
                callback = function() G_reader_settings:flipNilOrTrue("prerender_clean_history") end,
            },
            {
                text_func = function()
                    return T(_("Cache size limit: %1 MB (used: %2)"), getCacheLimitMB(), formatMB(cacheDirSize()))
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local dialog
                    dialog = InputDialog:new{
                        title = _("crengine disk cache limit (MB)"),
                        input = tostring(getCacheLimitMB()),
                        input_type = "number",
                        description = _("Least recently used book caches are deleted above this size. Takes effect after restart."),
                        buttons = {{
                            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
                            { text = _("Save & restart"), is_enter_default = true, callback = function()
                                local v = tonumber(dialog:getInputText())
                                UIManager:close(dialog)
                                if v and v >= 16 then
                                    G_reader_settings:saveSetting("cre_disk_cache_max_size", math.floor(v))
                                    G_reader_settings:flush()
                                    UIManager:askForRestart()
                                end
                            end },
                        }},
                    }
                    UIManager:show(dialog)
                    dialog:onShowKeyboard()
                end,
            },
        },
    }
end

return Prerender
