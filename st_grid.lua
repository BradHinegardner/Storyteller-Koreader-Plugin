-- SPDX-License-Identifier: AGPL-3.0-or-later

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("gettext")

local Screen = Device.screen

local GridCell = InputContainer:extend{
    width = 200,
    height = 300,
    on_tap = nil,
    on_hold = nil,
}

function GridCell:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.ges_events = {
        TapCell = {
            GestureRange:new{
                ges = "tap",
                range = self.dimen,
            },
        },
        HoldCell = {
            GestureRange:new{
                ges = "hold",
                range = self.dimen,
            },
        },
    }
end

function GridCell:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    InputContainer.paintTo(self, bb, x, y)
end

function GridCell:onTapCell()
    if self.on_tap then
        self.on_tap()
    end
    return true
end

function GridCell:onHoldCell()
    if self.on_hold then
        self.on_hold()
    end
    return true
end

local StorytellerGrid = InputContainer:extend{
    title = "Storyteller",
    item_table = nil,
    page = 1,
    paths = nil,
    onLeftButtonTap = nil,
    onLeftButtonHold = nil,
    onReturn = nil,
    onPageRendered = nil,
}

function StorytellerGrid:init()
    self.item_table = self.item_table or {}
    self.paths = self.paths or {}
    self.page = 1
    self.dimen = Geom:new{
        x = 0,
        y = 0,
        w = Screen:getWidth(),
        h = Screen:getHeight(),
    }
    if Device:hasKeys() then
        self.key_events = {
            NextPage = { { Device.input.group.PgFwd } },
            PrevPage = { { Device.input.group.PgBack } },
            Back = { { Device.input.group.Back } },
        }
    end
    if Device:isTouchDevice() then
        self.ges_events = {
            SwipeGrid = {
                GestureRange:new{
                    ges = "swipe",
                    range = self.dimen,
                },
            },
        }
    end
    self:rebuild()
end

function StorytellerGrid:gridGeometry()
    local sw = Screen:getWidth()
    local sh = Screen:getHeight()
    local cols = sw > sh and 4 or 3
    local rows = sw > sh and 2 or 3
    return sw, sh, cols, rows, cols * rows
end

function StorytellerGrid:pageCount()
    local _sw, _sh, _cols, _rows, per_page = self:gridGeometry()
    local count = #self.item_table
    if count == 0 then
        return 1
    end
    return math.ceil(count / per_page)
end

function StorytellerGrid:pageItems()
    local _sw, _sh, _cols, _rows, per_page = self:gridGeometry()
    local total_pages = self:pageCount()
    if self.page < 1 then self.page = 1 end
    if self.page > total_pages then self.page = total_pages end
    local start_idx = (self.page - 1) * per_page + 1
    local end_idx = math.min(#self.item_table, start_idx + per_page - 1)
    local slice = {}
    for i = start_idx, end_idx do
        table.insert(slice, self.item_table[i])
    end
    return slice
end

function StorytellerGrid:buildCoverWidget(item, cover_w, cover_h)
    local border_color = Blitbuffer.COLOR_GRAY
    local placeholder_bg = Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE
    if item.cover_path then
        local ok, img = pcall(function()
            return ImageWidget:new{
                file = item.cover_path,
                width = cover_w,
                height = cover_h,
                scale_factor = 0,
                file_do_cache = false,
            }
        end)
        if ok and img then
            return CenterContainer:new{
                dimen = Geom:new{ w = cover_w, h = cover_h },
                FrameContainer:new{
                    bordersize = Size.border.thin,
                    padding = 0,
                    margin = 0,
                    color = border_color,
                    background = Blitbuffer.COLOR_WHITE,
                    img,
                },
            }
        end
    end
    local pad = Size.padding.small or 8
    local text_w = math.max(40, cover_w - pad * 2)
    local text_h = math.max(40, cover_h - pad * 2)
    local placeholder_text = item.cover_title or item.text or ""
    if #placeholder_text > 64 then
        placeholder_text = placeholder_text:sub(1, 61) .. "..."
    end
    return FrameContainer:new{
        width = cover_w,
        height = cover_h,
        bordersize = Size.border.thin,
        padding = pad,
        margin = 0,
        color = border_color,
        background = placeholder_bg,
        CenterContainer:new{
            dimen = Geom:new{ w = text_w, h = text_h },
            TextBoxWidget:new{
                text = placeholder_text,
                face = Font:getFace("smallinfofont"),
                width = text_w,
                height = text_h,
                height_adjust = true,
                height_overflow_show_ellipsis = true,
                alignment = "center",
                fgcolor = Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK,
            },
        },
    }
end

function StorytellerGrid:buildCell(item, cell_w, cell_h)
    if not item then
        return HorizontalSpan:new{ width = cell_w }
    end
    local h_pad = Size.padding.small or 8
    local v_pad = Size.padding.small or 8
    local gap = Size.padding.tiny or 4
    local border = Size.border.thin or 1
    local inner_w = math.max(60, cell_w - h_pad * 2)
    local inner_h = math.max(100, cell_h - v_pad * 2)
    local title_face = Font:getFace("xx_smallinfofont")
    local meta_face = Font:getFace("xx_smallinfofont")
    local title_widget = TextWidget:new{
        text = item.title_line or item.text or "",
        face = title_face,
        bold = true,
        max_width = inner_w,
        fgcolor = Blitbuffer.COLOR_BLACK,
    }
    local sub_text = item.sub_line or ""
    local sub_widget = TextWidget:new{
        text = sub_text ~= "" and sub_text or " ",
        face = meta_face,
        max_width = inner_w,
        fgcolor = Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_GRAY,
    }
    local title_h = title_widget:getSize().h
    local sub_h = sub_widget:getSize().h
    local max_cover_h = math.max(60, inner_h - title_h - sub_h - (gap * 2) - (border * 2) - 4)
    local max_cover_w = math.max(40, inner_w - (border * 2))
    local cover_h = max_cover_h
    local cover_w = math.floor(cover_h * 2 / 3)
    if cover_w > max_cover_w then
        cover_w = max_cover_w
        cover_h = math.floor(cover_w * 3 / 2)
    end
    cover_w = math.max(40, cover_w)
    cover_h = math.max(60, math.min(max_cover_h, cover_h))

    local cover_box = CenterContainer:new{
        dimen = Geom:new{ w = inner_w, h = max_cover_h + (border * 2) },
        self:buildCoverWidget(item, cover_w, cover_h),
    }
    local content = FrameContainer:new{
        width = inner_w,
        height = inner_h,
        bordersize = 0,
        padding_left = h_pad,
        padding_right = h_pad,
        padding_top = v_pad,
        padding_bottom = v_pad,
        margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "center",
            cover_box,
            VerticalSpan:new{ width = gap },
            title_widget,
            sub_widget,
        },
    }
    return GridCell:new{
        width = cell_w,
        height = cell_h,
        on_tap = function()
            if item.select_enabled == false then
                return
            end
            if item.callback then
                item.callback()
            end
        end,
        on_hold = function()
            if item.select_enabled == false then
                return
            end
            if item.hold_callback then
                item.hold_callback()
            end
        end,
        [1] = content,
    }
end

function StorytellerGrid:buildFooter(sw)
    local total_pages = self:pageCount()
    local has_back = self.paths and #self.paths > 0
    local btn_w = math.floor(sw / 7)
    local prev_btn = Button:new{
        text = "‹",
        width = btn_w,
        bordersize = 0,
        enabled = self.page > 1,
        callback = function() self:onPrevPage() end,
    }
    local next_btn = Button:new{
        text = "›",
        width = btn_w,
        bordersize = 0,
        enabled = self.page < total_pages,
        callback = function() self:onNextPage() end,
    }
    local back_btn = Button:new{
        text = has_back and "↩" or "☰",
        width = btn_w,
        bordersize = 0,
        callback = function()
            if has_back and self.onReturn then
                self:onReturn()
            elseif self.onLeftButtonTap then
                self:onLeftButtonTap()
            end
        end,
    }
    local page_label = TextWidget:new{
        text = string.format("Page %d of %d (%d)", self.page, total_pages, #self.item_table),
        face = Font:getFace("smallinfofont"),
        max_width = math.max(80, sw - btn_w * 3 - 40),
    }
    local footer_h = math.max(prev_btn:getSize().h, page_label:getSize().h) + (Size.padding.small or 8) * 2
    local footer = FrameContainer:new{
        width = sw,
        height = footer_h,
        bordersize = 0,
        padding = Size.padding.small or 8,
        margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{
            dimen = Geom:new{ w = sw - (Size.padding.small or 8) * 2, h = footer_h - (Size.padding.small or 8) * 2 },
            HorizontalGroup:new{
                align = "center",
                back_btn,
                prev_btn,
                HorizontalSpan:new{ width = Size.padding.default or 12 },
                page_label,
                HorizontalSpan:new{ width = Size.padding.default or 12 },
                next_btn,
            },
        },
    }
    return footer, footer_h
end

function StorytellerGrid:rebuild()
    local sw, sh, cols, rows = self:gridGeometry()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }

    local title_bar = TitleBar:new{
        width = sw,
        fullscreen = true,
        align = "center",
        title = self.title or "Storyteller",
        left_icon = "appbar.menu",
        left_icon_tap_callback = function()
            if self.onLeftButtonTap then
                self:onLeftButtonTap()
            end
        end,
        left_icon_hold_callback = function()
            if self.onLeftButtonHold then
                self:onLeftButtonHold()
            end
        end,
        close_callback = function()
            self:onClose()
        end,
        show_parent = self,
    }
    local title_h = title_bar:getHeight()
    local footer, footer_h = self:buildFooter(sw)

    local body_h = math.max(200, sh - title_h - footer_h - 16)
    local slice = self:pageItems()
    local body_widget

    if #slice == 0 or (#slice == 1 and slice[1].select_enabled == false) then
        local msg = (#slice == 1 and slice[1].text) or "No downloadable books found."
        body_widget = CenterContainer:new{
            dimen = Geom:new{ w = sw, h = body_h },
            TextBoxWidget:new{
                text = msg,
                face = Font:getFace("cfont", 22),
                width = math.max(120, sw - 80),
                alignment = "center",
                fgcolor = Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_GRAY,
            },
        }
    else
        local outer_pad = Size.padding.default or 12
        local grid_w = math.max(200, sw - outer_pad * 2)
        local cell_w = math.floor(grid_w / cols)
        local cell_h = math.floor(body_h / rows)
        local vgroup = VerticalGroup:new{ align = "center" }
        for r = 1, rows do
            local row_start = (r - 1) * cols + 1
            if row_start <= #slice then
                local hgroup = HorizontalGroup:new{ align = "center" }
                for c = 1, cols do
                    local idx = (r - 1) * cols + c
                    table.insert(hgroup, self:buildCell(slice[idx], cell_w, cell_h))
                end
                table.insert(vgroup, hgroup)
            else
                table.insert(vgroup, VerticalSpan:new{ width = cell_h })
            end
        end
        body_widget = CenterContainer:new{
            dimen = Geom:new{ w = sw, h = body_h },
            vgroup,
        }
    end

    self[1] = FrameContainer:new{
        width = sw,
        height = sh,
        bordersize = 0,
        padding = 0,
        margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "left",
            title_bar,
            body_widget,
            footer,
        },
    }
    UIManager:setDirty(self, "ui")
    if self.onPageRendered then
        self:onPageRendered(slice)
    end
end

function StorytellerGrid:switchItemTable(title, items, keep_page)
    self.title = title or self.title
    self.item_table = items or {}
    if not keep_page then
        self.page = 1
    end
    self:rebuild()
end

function StorytellerGrid:onNextPage()
    if self.page < self:pageCount() then
        self.page = self.page + 1
        self:rebuild()
    end
    return true
end

function StorytellerGrid:onPrevPage()
    if self.page > 1 then
        self.page = self.page - 1
        self:rebuild()
    end
    return true
end

function StorytellerGrid:onSwipeGrid(_, ges)
    if ges.direction == "west" then
        return self:onNextPage()
    elseif ges.direction == "east" then
        return self:onPrevPage()
    end
    return false
end

function StorytellerGrid:onBack()
    if self.paths and #self.paths > 0 and self.onReturn then
        return self:onReturn()
    end
    return self:onClose()
end

function StorytellerGrid:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.dimen
    end)
    return true
end

function StorytellerGrid:onCloseWidget()
    UIManager:setDirty(nil, "ui")
end

function StorytellerGrid:onClose()
    UIManager:close(self)
    return true
end

return StorytellerGrid
