-- SPDX-License-Identifier: AGPL-3.0-or-later

local ButtonDialog = require("ui/widget/buttondialog")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")

local Models = require("st_models")

local Browser = {}

local function asList(value)
    if type(value) ~= "table" then
        return {}
    end
    return value
end

local function relationContains(relations, uuid)
    if type(relations) ~= "table" then
        return false
    end
    for _, relation in ipairs(relations) do
        if type(relation) == "table" and relation.uuid == uuid then
            return true
        end
    end
    return false
end

local function relationNames(relations)
    if type(relations) ~= "table" then
        return nil
    end
    local names = {}
    for _, relation in ipairs(relations) do
        if type(relation) == "table" and Models.isNonEmptyString(relation.name) then
            local label = relation.name
            local pos = tonumber(relation.position)
            if pos then
                label = label .. " (#" .. tostring(pos) .. ")"
            end
            table.insert(names, label)
        end
    end
    if #names == 0 then
        return nil
    end
    return table.concat(names, ", ")
end

local function copyFilteredBooks(books, predicate)
    local result = {}
    for _, book in ipairs(books) do
        if predicate(book) then
            table.insert(result, book)
        end
    end
    return result
end

local function sortByTitle(books)
    table.sort(books, function(a, b)
        return Models.lowerTitle(a) < Models.lowerTitle(b)
    end)
end

local function stripHtml(text)
    if not Models.isNonEmptyString(text) then
        return nil
    end
    local s = text
    s = s:gsub("<%s*[bB][rR]%s*/?>", "\n")
    s = s:gsub("</%s*[pP]%s*>", "\n\n")
    s = s:gsub("<[^>]+>", "")
    s = s:gsub("&nbsp;", " ")
    s = s:gsub("&amp;", "&")
    s = s:gsub("&lt;", "<")
    s = s:gsub("&gt;", ">")
    s = s:gsub("&quot;", "\"")
    s = s:gsub("&#39;", "'")
    s = s:gsub("&apos;", "'")
    s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
    s = s:gsub("\n\n\n+", "\n\n")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then
        return nil
    end
    return s
end

local function bookProgressPercent(book)
    local position = type(book) == "table" and book.position
    local locator = type(position) == "table" and position.locator
    local locations = type(locator) == "table" and locator.locations
    local progression = type(locations) == "table" and tonumber(locations.totalProgression)
    if not progression or progression <= 0 then
        return nil
    end
    return tostring(math.floor(Models.clamp(progression, 0, 1) * 100 + 0.5)) .. "%"
end

local function isFile(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    return lfs.attributes(path, "mode") == "file"
end

local function ensureDir(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    if lfs.attributes(path, "mode") == "directory" then
        return true
    end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= path and parent ~= "" and not ensureDir(parent) then
        return false
    end
    return lfs.mkdir(path) == true or lfs.attributes(path, "mode") == "directory"
end

local function hasScreen()
    local ok, device = pcall(require, "device")
    return ok and type(device) == "table" and device.screen ~= nil
end

function Browser:new(plugin)
    local obj = {
        plugin = plugin,
        menu = nil,
        books = {},
        collections = {},
        series = {},
        nav_stack = {},
        current_view = nil,
        last_shelf = nil,
        failed_covers = {},
        cover_request_gen = 0,
    }
    setmetatable(obj, { __index = self })
    return obj
end

function Browser:viewMode()
    return self.plugin.config:get("view_mode", "grid")
end

function Browser:useGrid()
    return self:viewMode() == "grid" and hasScreen()
end

function Browser:coverCacheDir()
    local data_dir = require("datastorage"):getDataDir()
    if type(data_dir) ~= "string" or data_dir == "" then
        return nil
    end
    local dir = data_dir .. "/cache/storyteller_covers_v2"
    if ensureDir(dir) then
        return dir
    end
    return nil
end

function Browser:coverPathFor(book_uuid)
    if not Models.isNonEmptyString(book_uuid) then
        return nil
    end
    local dir = self:coverCacheDir()
    if not dir then
        return nil
    end
    local safe = tostring(book_uuid):gsub("[^%w%-_]", "_")
    return dir .. "/" .. safe .. ".jpg"
end

function Browser:cachedCoverPath(book_uuid)
    local path = self:coverPathFor(book_uuid)
    if path and isFile(path) then
        return path
    end
    return nil
end

function Browser:fetchCoversForItems(items)
    if not self.menu or not self.plugin.api or not self.plugin.api.downloadCoversBatch then
        return
    end
    local missing = {}
    local seen = {}
    for _, item in ipairs(items or {}) do
        local uuid = type(item) == "table" and item.cover_uuid
        if uuid and not seen[uuid] and not self.failed_covers[uuid] and not item.cover_path then
            local path = self:coverPathFor(uuid)
            if path and not isFile(path) then
                seen[uuid] = true
                table.insert(missing, { uuid = uuid, path = path })
            end
        end
    end
    if #missing == 0 then
        return
    end
    self.plugin.log:info("cover_batch_start", { count = #missing })
    local Async = require("st_async")
    Async:cancel(self, "covers")
    self.cover_request_gen = self.cover_request_gen + 1
    local gen = self.cover_request_gen
    local target_menu = self.menu
    self.plugin.api:run(function()
        local res = self.plugin.api:downloadCoversBatch(missing)
        self.plugin.log:info("cover_batch_done", {
            ok = res and res.ok,
            fetched = res and res.fetched,
            kind = res and res.kind,
        })
        if self.menu ~= target_menu or self.cover_request_gen ~= gen then
            return
        end
        local any_new = false
        for _, entry in ipairs(missing) do
            if isFile(entry.path) then
                any_new = true
                for _, item in ipairs(target_menu.item_table or {}) do
                    if item.cover_uuid == entry.uuid then
                        item.cover_path = entry.path
                    end
                end
            else
                self.failed_covers[entry.uuid] = true
            end
        end
        if any_new and target_menu.rebuild and self.menu == target_menu then
            target_menu:rebuild()
        end
    end, {
        owner = self,
        key = "covers",
        guard = function()
            return self.menu == target_menu and self.cover_request_gen == gen
        end,
    })
end

function Browser:syncMenuPaths()
    if not self.menu then
        return
    end
    self.menu.paths = self.menu.paths or {}
    while #self.menu.paths > 0 do
        table.remove(self.menu.paths)
    end
    for i = 1, #self.nav_stack do
        self.menu.paths[i] = self.nav_stack[i].title or ""
    end
end

function Browser:pushView(render_fn, title)
    if self.current_view then
        table.insert(self.nav_stack, self.current_view)
    end
    self.current_view = { render = render_fn, title = title }
    self:syncMenuPaths()
    render_fn()
end

function Browser:setTopView(shelf_id, render_fn, title)
    self.nav_stack = {}
    self.last_shelf = shelf_id
    self.current_view = { render = render_fn, title = title }
    self:syncMenuPaths()
    render_fn()
end

function Browser:goBack()
    if #self.nav_stack == 0 then
        self:showShelfSwitcher()
        return true
    end
    local prev = table.remove(self.nav_stack)
    self.current_view = prev
    self:syncMenuPaths()
    if prev and prev.render then
        prev.render()
    else
        self:showDefaultShelf()
    end
    return true
end

function Browser:refreshCurrentView()
    if self.current_view and self.current_view.render then
        self.current_view.render()
    else
        self:showDefaultShelf()
    end
end

function Browser:createBrowserWidget()
    local widget
    if self:useGrid() then
        local StorytellerGrid = require("st_grid")
        widget = StorytellerGrid:new{
            title = "Storyteller",
            item_table = {
                { text = "Loading library...", dim = true, select_enabled = false },
            },
            paths = {},
            onPageRendered = function(_, slice)
                UIManager:nextTick(function()
                    self:fetchCoversForItems(slice)
                end)
            end,
        }
    else
        widget = Menu:new{
            title = "Storyteller",
            item_table = {
                { text = "Loading library...", dim = true, select_enabled = false },
            },
            is_borderless = true,
            is_popout = false,
            title_bar_left_icon = "appbar.menu",
            paths = {},
        }
        widget.onMenuHold = function(_, item)
            if type(item) == "table" and item.hold_callback then
                item.hold_callback()
                return true
            end
            return false
        end
    end
    widget.onLeftButtonTap = function()
        self:showShelfSwitcher()
    end
    widget.onLeftButtonHold = function()
        self:promptSearch()
    end
    widget.onReturn = function()
        return self:goBack()
    end
    -- Do not set close_callback: KOReader's Menu:onMenuSelect invokes
    -- close_callback after every leaf item selection, which would dismiss
    -- the browser whenever a shelf, collection, series, or book is tapped.
    local on_close_widget = widget.onCloseWidget
    widget.onCloseWidget = function(w, ...)
        if self.menu == w then
            self.menu = nil
            self.nav_stack = {}
            self.current_view = nil
            require("st_async"):cancel(self)
        end
        if on_close_widget then
            return on_close_widget(w, ...)
        end
    end
    return widget
end

function Browser:toggleViewMode()
    local next_mode = self:viewMode() == "grid" and "list" or "grid"
    self.plugin.config:set("view_mode", next_mode)
    if not self.menu then
        return
    end
    local saved_stack = self.nav_stack
    local saved_view = self.current_view
    local old_menu = self.menu
    self.menu = nil
    require("st_async"):cancel(self, "covers")
    UIManager:close(old_menu)
    local new_menu = self:createBrowserWidget()
    self.menu = new_menu
    self.nav_stack = saved_stack
    self.current_view = saved_view
    self:syncMenuPaths()
    UIManager:show(new_menu)
    self:refreshCurrentView()
end

function Browser:open()
    local server_url = self.plugin.config:get("server_url")
    local user_id = self.plugin.config:get("user_id")
    self.plugin.api:whenConnected(function()
        if self.plugin.config:get("server_url") ~= server_url
                or self.plugin.config:get("user_id") ~= user_id then
            return
        end
        if self.menu then
            UIManager:close(self.menu)
        end
        self.nav_stack = {}
        self.current_view = nil
        local widget = self:createBrowserWidget()
        self.menu = widget
        UIManager:show(widget)
        self:load()
    end, {owner=self,key="library"})
end

function Browser:reload()
    local server_url = self.plugin.config:get("server_url")
    local user_id = self.plugin.config:get("user_id")
    self.failed_covers = {}
    if self.menu then
        self.menu:switchItemTable("Storyteller", {
            { text = "Refreshing library...", dim = true, select_enabled = false },
        })
    end
    self.plugin.api:whenConnected(function()
        if not self.menu then
            return
        end
        if self.plugin.config:get("server_url") ~= server_url
                or self.plugin.config:get("user_id") ~= user_id then
            return
        end
        self:load()
    end, {owner=self,key="library"})
end

function Browser:load()
    local books_result = self.plugin.api:listBooks()
    local collections_result = self.plugin.api:listCollections()
    local series_result = self.plugin.api:listSeries()
    if not books_result.ok then
        self.plugin.log:warn("library_load_failed", {
            books = books_result.kind,
            collections = collections_result.kind,
            series = series_result.kind,
        })
        if self.menu then
            self.menu:switchItemTable("Storyteller", {
                { text = "Failed to load Storyteller library data.", dim = true, select_enabled = false },
                { text = "Tap to retry", callback = function() self:reload() end },
            })
        end
        UIManager:show(InfoMessage:new{ text = "Failed to load Storyteller library data." })
        return
    end
    if not collections_result.ok or not series_result.ok then
        self.plugin.log:warn("library_partial_load_failed", {
            collections = collections_result.kind,
            series = series_result.kind,
        })
    end
    self.books = copyFilteredBooks(asList(books_result.data), function(book)
        return type(book) == "table" and book.uuid and Models.hasDownloadableFormat(book)
    end)
    self.collections = collections_result.ok and asList(collections_result.data) or {}
    self.series = series_result.ok and asList(series_result.data) or {}
    self:showDefaultShelf()
end

function Browser:countBooks(predicate)
    local count = 0
    for _, book in ipairs(self.books) do
        if predicate(book) then
            count = count + 1
        end
    end
    return count
end

function Browser:currentlyReadingCount()
    return self:countBooks(function(book)
        return type(book.status) == "table" and book.status.name == "Reading"
    end)
end

function Browser:collectAuthors()
    local by_key = {}
    local list = {}
    for _, book in ipairs(self.books) do
        if type(book.authors) == "table" then
            local seen_in_book = {}
            for _, author in ipairs(book.authors) do
                if type(author) == "table" and Models.isNonEmptyString(author.name) then
                    local key = string.lower(author.name)
                    if not seen_in_book[key] then
                        seen_in_book[key] = true
                        if not by_key[key] then
                            by_key[key] = { name = author.name, books = {} }
                            table.insert(list, by_key[key])
                        end
                        table.insert(by_key[key].books, book)
                    end
                end
            end
        end
    end
    table.sort(list, function(a, b)
        return string.lower(a.name) < string.lower(b.name)
    end)
    return list
end

function Browser:showDefaultShelf()
    if self.last_shelf == "recently_added" then
        self:showRecentlyAdded()
    elseif self.last_shelf == "all_books" then
        self:showAllBooks()
    elseif self.last_shelf == "collections" then
        self:showCollections()
    elseif self.last_shelf == "series" then
        self:showSeries()
    elseif self.last_shelf == "authors" then
        self:showAuthors()
    elseif self:currentlyReadingCount() > 0 then
        self:showCurrentlyReading()
    else
        self:showRecentlyAdded()
    end
end

function Browser:showShelfSwitcher()
    if not self.menu then
        return
    end
    local authors = self:collectAuthors()
    local dialog
    local function pick(fn)
        return function()
            UIManager:close(dialog)
            fn()
        end
    end
    local toggle_label = self:viewMode() == "grid" and _("List view") or _("Cover grid")
    local buttons = {
        {{
            text = string.format("Currently Reading (%d)", self:currentlyReadingCount()),
            callback = pick(function() self:showCurrentlyReading() end),
        }},
        {{
            text = string.format("Recently Added (%d)", #self.books),
            callback = pick(function() self:showRecentlyAdded() end),
        }},
        {{
            text = string.format("All Books (%d)", #self.books),
            callback = pick(function() self:showAllBooks() end),
        }},
        {
            {
                text = string.format("Collections (%d)", #self.collections),
                callback = pick(function() self:showCollections() end),
            },
            {
                text = string.format("Series (%d)", #self.series),
                callback = pick(function() self:showSeries() end),
            },
        },
        {{
            text = string.format("Authors (%d)", #authors),
            callback = pick(function() self:showAuthors() end),
        }},
        {
            {
                text = _("Search..."),
                callback = pick(function() self:promptSearch() end),
            },
            {
                text = toggle_label,
                callback = pick(function() self:toggleViewMode() end),
            },
        },
        {
            {
                text = _("Refresh"),
                callback = pick(function() self:reload() end),
            },
            {
                text = _("Settings"),
                callback = pick(function()
                    if self.plugin.showSettingsMenu then
                        self.plugin:showSettingsMenu()
                    end
                end),
            },
        },
    }
    dialog = ButtonDialog:new{
        title = _("Storyteller Library"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function Browser:promptSearch()
    local dialog
    dialog = InputDialog:new{
        title = _("Search Storyteller library"),
        input = "",
        input_hint = _("Title, author, series, or collection"),
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        local query = dialog:getInputText()
                        UIManager:close(dialog)
                        self:showSearchResults(query)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then
        dialog:onShowKeyboard()
    end
end

function Browser:showSearchResults(query)
    local trimmed = tostring(query or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed == "" then
        return
    end
    local needle = string.lower(trimmed)
    local matches = copyFilteredBooks(self.books, function(book)
        if Models.lowerTitle(book):find(needle, 1, true) then
            return true
        end
        local author = Models.authorText(book)
        if author and string.lower(author):find(needle, 1, true) then
            return true
        end
        local series_text = relationNames(book.series)
        if series_text and string.lower(series_text):find(needle, 1, true) then
            return true
        end
        local collection_text = relationNames(book.collections)
        if collection_text and string.lower(collection_text):find(needle, 1, true) then
            return true
        end
        return false
    end)
    sortByTitle(matches)
    local title = string.format("Search: %s", trimmed)
    self:pushView(function()
        self:renderBookList(title, matches)
    end, title)
end

function Browser:rootItems()
    local authors = self:collectAuthors()
    return {
        {
            text = "Currently Reading",
            mandatory = self:currentlyReadingCount(),
            callback = function() self:showCurrentlyReading() end,
        },
        {
            text = "Recently Added",
            mandatory = #self.books,
            callback = function() self:showRecentlyAdded() end,
        },
        {
            text = "All books",
            mandatory = #self.books,
            callback = function() self:showAllBooks() end,
        },
        {
            text = "Collections",
            mandatory = #self.collections,
            callback = function() self:showCollections() end,
        },
        {
            text = "Series",
            mandatory = #self.series,
            callback = function() self:showSeries() end,
        },
        {
            text = "Authors",
            mandatory = #authors,
            callback = function() self:showAuthors() end,
        },
    }
end

function Browser:showRoot()
    if self.menu then
        self.nav_stack = {}
        self.current_view = { render = function() self:showRoot() end, title = "Storyteller" }
        self:syncMenuPaths()
        self.menu:switchItemTable("Storyteller", self:rootItems())
    end
end

function Browser:localBookState(book, dir, dir_names)
    local dl = self.plugin.downloader
    if not dl or not dl.findExisting then
        return nil, nil, nil
    end
    local preferred = self.plugin.config:get("preferred_format", "ebook")
    local format = Models.selectFormat(book, preferred)
    if not format then
        return nil, nil, nil
    end
    local path, state = dl:findExisting(book, format, dir, dir_names)
    if path then
        return path, state, format
    end
    local other = format == "readaloud" and "ebook" or "readaloud"
    if Models.isDownloadableRelation(book, other) then
        local other_path, other_state = dl:findExisting(book, other, dir, dir_names)
        if other_path then
            return other_path, other_state, other
        end
    end
    return nil, nil, format
end

function Browser:bookBadge(book, local_state)
    -- Keep mandatory strictly compact (<= ~12 chars) so KOReader's MenuItem
    -- never computes a non-positive max_width for the left title TextWidget.
    local parts = {}
    if local_state == "fresh" then
        table.insert(parts, "✓")
    elseif local_state == "stale" then
        table.insert(parts, "↻")
    end
    local pct = bookProgressPercent(book)
    if pct then
        table.insert(parts, pct)
    end
    if Models.isDownloadableRelation(book, "readaloud") then
        table.insert(parts, "RA")
    elseif Models.isDownloadableRelation(book, "ebook") then
        table.insert(parts, "EPUB")
    end
    if #parts == 0 then
        return nil
    end
    return table.concat(parts, " ")
end

function Browser:bookItem(book, opts)
    opts = opts or {}
    local title = Models.bookTitle(book)
    local author = Models.authorText(book)
    local prefix = ""
    if opts.series_uuid then
        local pos = self:seriesPosition(book, opts.series_uuid)
        if pos then
            prefix = "#" .. tostring(pos) .. " "
        end
    end
    local label = prefix .. (author and (title .. " - " .. author) or title)
    local badge = self:bookBadge(book, opts.local_state)
    local sub_parts = {}
    if badge then table.insert(sub_parts, badge) end
    if author then table.insert(sub_parts, author) end
    return {
        text = label,
        mandatory = badge,
        title_line = prefix .. title,
        sub_line = table.concat(sub_parts, " · "),
        cover_title = title,
        cover_uuid = book.uuid,
        cover_path = self:cachedCoverPath(book.uuid),
        callback = function()
            self:showBookDetails(book)
        end,
        hold_callback = function()
            self:quickAction(book)
        end,
    }
end

function Browser:quickAction(book)
    local dl = self.plugin.downloader
    if dl and dl.quickOpenOrDownload then
        dl:quickOpenOrDownload(book, nil, {
            on_complete = function()
                self:refreshCurrentView()
            end,
        })
    elseif dl and dl.selectAndOpen then
        dl:selectAndOpen(book)
    end
end

function Browser:showBookDetails(book)
    local dl = self.plugin.downloader
    local dir = dl and dl.defaultDir and dl:defaultDir() or nil
    local dir_names = (dl and dl.listDirNames and dir) and dl:listDirNames(dir) or nil
    local _local_path, local_state, local_format = self:localBookState(book, dir, dir_names)

    local has_ra = Models.isDownloadableRelation(book, "readaloud")
    local has_ebook = Models.isDownloadableRelation(book, "ebook")

    local meta_lines = {}
    local author = Models.authorText(book)
    if author then
        table.insert(meta_lines, "Author: " .. author)
    end
    local series_text = relationNames(book.series)
    if series_text then
        table.insert(meta_lines, "Series: " .. series_text)
    end
    local collections_text = relationNames(book.collections)
    if collections_text then
        table.insert(meta_lines, "Collections: " .. collections_text)
    end
    local status_name = type(book.status) == "table" and Models.isNonEmptyString(book.status.name) and book.status.name
    local pct = bookProgressPercent(book)
    if status_name or pct then
        local status_line = "Status: " .. (status_name or "In progress")
        if pct then
            status_line = status_line .. " (" .. pct .. ")"
        end
        table.insert(meta_lines, status_line)
    end
    local ts = Models.positionTimestamp(book.position)
    if ts and ts > 0 then
        table.insert(meta_lines, "Last synced: " .. Models.formatTimestamp(ts))
    end
    local formats = {}
    if has_ra then table.insert(formats, "Read Aloud") end
    if has_ebook then table.insert(formats, "Standard EPUB") end
    if #formats > 0 then
        table.insert(meta_lines, "Formats: " .. table.concat(formats, ", "))
    end
    if local_state == "fresh" then
        table.insert(meta_lines, "Local: Downloaded (" .. Models.formatLabel(local_format) .. ")")
    elseif local_state == "stale" then
        table.insert(meta_lines, "Local: Update available (" .. Models.formatLabel(local_format) .. ")")
    else
        table.insert(meta_lines, "Local: Not downloaded")
    end
    if dir then
        table.insert(meta_lines, "Folder: " .. dir)
    end
    local description = stripHtml(book.description)

    local dialog
    local function act(fn)
        return function()
            UIManager:close(dialog)
            fn()
        end
    end
    local function triggerDownload(format, auto_open)
        if dl and dl.downloadForBook then
            dl:downloadForBook(book, format, {
                auto_open = auto_open,
                on_complete = function()
                    self:refreshCurrentView()
                end,
            })
        elseif dl and dl.selectAndOpen then
            dl:selectAndOpen(book, format)
        end
    end

    local buttons = {}
    if local_state == "fresh" then
        local row1 = {
            {
                text = _("Open"),
                callback = act(function()
                    if dl and dl.selectAndOpen then
                        dl:selectAndOpen(book, local_format)
                    end
                end),
            },
        }
        local other_format = local_format == "readaloud" and "ebook" or "readaloud"
        if Models.isDownloadableRelation(book, other_format) then
            table.insert(row1, {
                text = "Get " .. Models.formatLabel(other_format),
                callback = act(function() triggerDownload(other_format, true) end),
            })
        end
        table.insert(buttons, row1)
    elseif local_state == "stale" then
        table.insert(buttons, {
            {
                text = _("Update & Open"),
                callback = act(function() triggerDownload(local_format, true) end),
            },
            {
                text = _("Update only"),
                callback = act(function() triggerDownload(local_format, false) end),
            },
        })
    else
        if has_ra and has_ebook then
            table.insert(buttons, {
                {
                    text = _("Read Aloud & Open"),
                    callback = act(function() triggerDownload("readaloud", true) end),
                },
                {
                    text = _("EPUB & Open"),
                    callback = act(function() triggerDownload("ebook", true) end),
                },
            })
            table.insert(buttons, {
                {
                    text = _("Download RA"),
                    callback = act(function() triggerDownload("readaloud", false) end),
                },
                {
                    text = _("Download EPUB"),
                    callback = act(function() triggerDownload("ebook", false) end),
                },
            })
        else
            local only_format = has_ra and "readaloud" or "ebook"
            table.insert(buttons, {
                {
                    text = _("Download & Open"),
                    callback = act(function() triggerDownload(only_format, true) end),
                },
                {
                    text = _("Download only"),
                    callback = act(function() triggerDownload(only_format, false) end),
                },
            })
        end
    end

    local footer_row = {}
    if dl and dl.chooseDefaultFolder then
        table.insert(footer_row, {
            text = _("Choose folder"),
            callback = act(function()
                dl:chooseDefaultFolder(function()
                    self:refreshCurrentView()
                    self:showBookDetails(book)
                end)
            end),
        })
    end
    table.insert(footer_row, {
        text = _("Close"),
        callback = function()
            UIManager:close(dialog)
        end,
    })
    table.insert(buttons, footer_row)

    local cover_path = self:cachedCoverPath(book.uuid)
    if hasScreen() then
        local ok, built = pcall(function()
            local Blitbuffer = require("ffi/blitbuffer")
            local ButtonTable = require("ui/widget/buttontable")
            local CenterContainer = require("ui/widget/container/centercontainer")
            local Device = require("device")
            local Font = require("ui/font")
            local FrameContainer = require("ui/widget/container/framecontainer")
            local Geom = require("ui/geometry")
            local HorizontalGroup = require("ui/widget/horizontalgroup")
            local HorizontalSpan = require("ui/widget/horizontalspan")
            local ImageWidget = require("ui/widget/imagewidget")
            local InputContainer = require("ui/widget/container/inputcontainer")
            local ScrollTextWidget = require("ui/widget/scrolltextwidget")
            local Size = require("ui/size")
            local TextBoxWidget = require("ui/widget/textboxwidget")
            local TitleBar = require("ui/widget/titlebar")
            local VerticalGroup = require("ui/widget/verticalgroup")
            local VerticalSpan = require("ui/widget/verticalspan")

            local Screen = Device.screen
            local sw, sh = Screen:getWidth(), Screen:getHeight()
            local pad = Size.padding.large or 20
            local inner_w = math.max(200, sw - pad * 2)
            local cover_w = math.floor(inner_w * 0.30)
            local cover_h = math.floor(cover_w * 3 / 2)
            local meta_w = math.max(120, inner_w - cover_w - pad)

            local DetailScreen = InputContainer:extend{
                covers_fullscreen = true,
                modal = true,
            }
            function DetailScreen:init()
                self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
                if Device:hasKeys() then
                    self.key_events = {
                        Close = { { Device.input.group.Back } },
                    }
                end
                local title_bar = TitleBar:new{
                    width = sw,
                    fullscreen = true,
                    align = "left",
                    with_bottom_line = true,
                    title = Models.bookTitle(book),
                    close_callback = function() UIManager:close(self) end,
                    show_parent = self,
                }
                local cover_widget
                if cover_path then
                    cover_widget = FrameContainer:new{
                        bordersize = Size.border.thin,
                        padding = 0,
                        margin = 0,
                        color = Blitbuffer.COLOR_GRAY,
                        background = Blitbuffer.COLOR_WHITE,
                        ImageWidget:new{
                            file = cover_path,
                            width = cover_w,
                            height = cover_h,
                            scale_factor = 0,
                            file_do_cache = false,
                        },
                    }
                else
                    cover_widget = FrameContainer:new{
                        width = cover_w,
                        height = cover_h,
                        bordersize = Size.border.thin,
                        padding = Size.padding.small or 8,
                        margin = 0,
                        color = Blitbuffer.COLOR_GRAY,
                        background = Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE,
                        CenterContainer:new{
                            dimen = Geom:new{ w = math.max(40, cover_w - 16), h = math.max(40, cover_h - 16) },
                            TextBoxWidget:new{
                                text = Models.bookTitle(book),
                                face = Font:getFace("smallinfofont"),
                                width = math.max(40, cover_w - 16),
                                height = math.max(40, cover_h - 16),
                                height_adjust = true,
                                height_overflow_show_ellipsis = true,
                                alignment = "center",
                            },
                        },
                    }
                end
                local meta_widget = TextBoxWidget:new{
                    text = table.concat(meta_lines, "\n"),
                    face = Font:getFace("smallinfofont"),
                    width = meta_w,
                }
                local top_row = HorizontalGroup:new{
                    align = "top",
                    cover_widget,
                    HorizontalSpan:new{ width = pad },
                    meta_widget,
                }
                local btn_table = ButtonTable:new{
                    width = inner_w,
                    buttons = buttons,
                    show_parent = self,
                }
                local top_h = math.max(cover_h, meta_widget:getSize().h)
                local used_h = title_bar:getHeight() + top_h + btn_table:getSize().h + pad * 5
                local desc_h = math.max(80, sh - used_h)
                local children = {
                    align = "center",
                    title_bar,
                    VerticalSpan:new{ width = pad },
                    top_row,
                    VerticalSpan:new{ width = pad },
                }
                if description then
                    table.insert(children, ScrollTextWidget:new{
                        text = description,
                        face = Font:getFace("smallinfofont"),
                        width = inner_w,
                        height = desc_h,
                        dialog = self,
                    })
                else
                    table.insert(children, VerticalSpan:new{ width = desc_h })
                end
                table.insert(children, VerticalSpan:new{ width = pad })
                table.insert(children, btn_table)
                table.insert(children, VerticalSpan:new{ width = pad })

                self[1] = FrameContainer:new{
                    width = sw,
                    height = sh,
                    bordersize = 0,
                    padding = 0,
                    margin = 0,
                    background = Blitbuffer.COLOR_WHITE,
                    VerticalGroup:new(children),
                }
            end
            function DetailScreen:onShow()
                UIManager:setDirty(self, function()
                    return "ui", self.dimen
                end)
                return true
            end
            function DetailScreen:onCloseWidget()
                UIManager:setDirty(nil, "ui")
            end
            function DetailScreen:onClose()
                UIManager:close(self)
                return true
            end
            local screen = DetailScreen:new{}
            dialog = screen
            return screen
        end)
        if ok and built then
            UIManager:show(built)
            return
        end
    end

    local full_lines = {}
    for _, line in ipairs(meta_lines) do
        table.insert(full_lines, line)
    end
    if description then
        table.insert(full_lines, "")
        table.insert(full_lines, description)
    end
    dialog = TextViewer:new{
        title = Models.bookTitle(book),
        text = table.concat(full_lines, "\n"),
        buttons_table = buttons,
    }
    UIManager:show(dialog)
end

function Browser:itemsForBooks(books, opts)
    opts = opts or {}
    local items = {}
    if #books == 0 then
        table.insert(items, { text = "No downloadable books found.", dim = true, select_enabled = false })
        return items
    end
    local dl = self.plugin.downloader
    local dir = dl and dl.defaultDir and dl:defaultDir() or nil
    local dir_names = (dl and dl.listDirNames and dir) and dl:listDirNames(dir) or nil
    for _, book in ipairs(books) do
        local _local_path, local_state = self:localBookState(book, dir, dir_names)
        table.insert(items, self:bookItem(book, {
            series_uuid = opts.series_uuid,
            local_state = local_state,
        }))
    end
    return items
end

function Browser:renderBookList(title, books, opts)
    if self.menu then
        self.menu:switchItemTable(title, self:itemsForBooks(books, opts))
    end
end

function Browser:showBookList(title, books, opts)
    self:renderBookList(title, books, opts)
end

function Browser:allBooks()
    local books = copyFilteredBooks(self.books, function() return true end)
    sortByTitle(books)
    return books
end

function Browser:showAllBooks()
    self:setTopView("all_books", function()
        self:renderBookList("All Books", self:allBooks())
    end, "All Books")
end

function Browser:showCurrentlyReading()
    self:setTopView("currently_reading", function()
        local books = copyFilteredBooks(self.books, function(book)
            return type(book.status) == "table" and book.status.name == "Reading"
        end)
        table.sort(books, function(a, b)
            local at = Models.positionTimestamp(a.position)
            local bt = Models.positionTimestamp(b.position)
            if at == bt then
                return Models.lowerTitle(a) < Models.lowerTitle(b)
            end
            return at > bt
        end)
        self:renderBookList("Currently Reading", books)
    end, "Currently Reading")
end

function Browser:showRecentlyAdded()
    self:setTopView("recently_added", function()
        local books = copyFilteredBooks(self.books, function() return true end)
        -- Precompute sort keys: parseDate's os.time{} is far too slow to run per comparison.
        local created = {}
        local titles = {}
        for _, book in ipairs(books) do
            created[book] = Models.parseDate(book.createdAt)
            titles[book] = Models.lowerTitle(book)
        end
        table.sort(books, function(a, b)
            if created[a] == created[b] then
                return titles[a] < titles[b]
            end
            return created[a] > created[b]
        end)
        self:renderBookList("Recently Added", books)
    end, "Recently Added")
end

function Browser:firstBookCover(books)
    if type(books) ~= "table" or #books == 0 then
        return nil, nil
    end
    local first = books[1]
    if type(first) == "table" and first.uuid then
        return first.uuid, self:cachedCoverPath(first.uuid)
    end
    return nil, nil
end

function Browser:showCollections()
    self:setTopView("collections", function()
        local items = {}
        local collections = asList(self.collections)
        table.sort(collections, function(a, b)
            return string.lower(a.name or "") < string.lower(b.name or "")
        end)
        if #collections == 0 then
            table.insert(items, { text = "No collections found.", dim = true, select_enabled = false })
        else
            for _, collection in ipairs(collections) do
                local collection_ref = collection
                local col_books = copyFilteredBooks(self.books, function(book)
                    return relationContains(book.collections, collection_ref.uuid)
                end)
                local count = #col_books
                local cover_uuid, cover_path = self:firstBookCover(col_books)
                local name = collection_ref.name or "Collection"
                table.insert(items, {
                    text = name,
                    mandatory = count,
                    title_line = name,
                    sub_line = string.format("%d %s", count, count == 1 and "book" or "books"),
                    cover_title = name,
                    cover_uuid = cover_uuid,
                    cover_path = cover_path,
                    callback = function()
                        self:pushView(function()
                            local books = copyFilteredBooks(self.books, function(book)
                                return relationContains(book.collections, collection_ref.uuid)
                            end)
                            sortByTitle(books)
                            self:renderBookList(name, books)
                        end, name)
                    end,
                })
            end
        end
        if self.menu then
            self.menu:switchItemTable("Collections", items)
        end
    end, "Collections")
end

function Browser:showSeries()
    self:setTopView("series", function()
        local items = {}
        local series = asList(self.series)
        table.sort(series, function(a, b)
            return string.lower(a.name or "") < string.lower(b.name or "")
        end)
        if #series == 0 then
            table.insert(items, { text = "No series found.", dim = true, select_enabled = false })
        else
            for _, series_item in ipairs(series) do
                local series_ref = series_item
                local ser_books = copyFilteredBooks(self.books, function(book)
                    return relationContains(book.series, series_ref.uuid)
                end)
                local count = #ser_books
                local cover_uuid, cover_path = self:firstBookCover(ser_books)
                local name = series_ref.name or "Series"
                table.insert(items, {
                    text = name,
                    mandatory = count,
                    title_line = name,
                    sub_line = string.format("%d %s", count, count == 1 and "book" or "books"),
                    cover_title = name,
                    cover_uuid = cover_uuid,
                    cover_path = cover_path,
                    callback = function()
                        self:showSeriesBooks(series_ref)
                    end,
                })
            end
        end
        if self.menu then
            self.menu:switchItemTable("Series", items)
        end
    end, "Series")
end

function Browser:showAuthors()
    self:setTopView("authors", function()
        local items = {}
        local authors = self:collectAuthors()
        if #authors == 0 then
            table.insert(items, { text = "No authors found.", dim = true, select_enabled = false })
        else
            for _, author in ipairs(authors) do
                local author_ref = author
                local count = #author_ref.books
                local cover_uuid, cover_path = self:firstBookCover(author_ref.books)
                table.insert(items, {
                    text = author_ref.name,
                    mandatory = count,
                    title_line = author_ref.name,
                    sub_line = string.format("%d %s", count, count == 1 and "book" or "books"),
                    cover_title = author_ref.name,
                    cover_uuid = cover_uuid,
                    cover_path = cover_path,
                    callback = function()
                        self:pushView(function()
                            local books = copyFilteredBooks(author_ref.books, function() return true end)
                            sortByTitle(books)
                            self:renderBookList(author_ref.name, books)
                        end, author_ref.name)
                    end,
                })
            end
        end
        if self.menu then
            self.menu:switchItemTable("Authors", items)
        end
    end, "Authors")
end

function Browser:seriesPosition(book, uuid)
    if type(book.series) ~= "table" then
        return nil
    end
    for _, relation in ipairs(book.series) do
        if type(relation) == "table" and relation.uuid == uuid then
            return tonumber(relation.position)
        end
    end
    return nil
end

function Browser:showSeriesBooks(series_item)
    local title = series_item.name or "Series"
    self:pushView(function()
        local books = copyFilteredBooks(self.books, function(book)
            return relationContains(book.series, series_item.uuid)
        end)
        table.sort(books, function(a, b)
            local ap = self:seriesPosition(a, series_item.uuid)
            local bp = self:seriesPosition(b, series_item.uuid)
            if ap and bp and ap ~= bp then
                return ap < bp
            elseif ap and not bp then
                return true
            elseif bp and not ap then
                return false
            end
            return Models.lowerTitle(a) < Models.lowerTitle(b)
        end)
        self:renderBookList(title, books, { series_uuid = series_item.uuid })
    end, title)
end

return Browser
