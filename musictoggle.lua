--[[
* Addons - Copyright (c) 2026 Ashita Development Team
* Contact: https://www.ashitaxi.com/
* Contact: https://discord.gg/Ashita
*
* This file is part of Ashita.
*
* Ashita is free software: you can redistribute it and/or modify
* it under the terms of the GNU General Public License as published by
* the Free Software Foundation, either version 3 of the License, or
* (at your option) any later version.
*
* Ashita is distributed in the hope that it will be useful,
* but WITHOUT ANY WARRANTY; without even the implied warranty of
* MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
* GNU General Public License for more details.
*
* You should have received a copy of the GNU General Public License
* along with Ashita.  If not, see <https://www.gnu.org/licenses/>.
--]]

addon.name    = 'musictoggle';
addon.author  = 'AddonsXI';
addon.version = '1.0.1';
addon.link    = 'https://github.com/AddonsXI';
addon.desc    = 'A music note icon you click to mute and unmute the game music.';

require('common');
local chat = require('chat');
local settings = require('settings');
local ffi = require('ffi');
local d3d8 = require('d3d8');
local imgui = require('imgui');

local C = ffi.C;

-- The music note the game already ships as a status icon, pulled from the resource
-- manager rather than a file so the addon stays small. Its head measures 18 by 16 in
-- the 32px source, so 19 renders it the same size as XIUI's 10px inventory dots.
local ICON_STATUS = 231;
local ICON_SIZE   = 19;

-- Long enough that a drag settles into a single write, short enough that a crash
-- right after moving the icon still keeps the new spot.
local SAVE_DELAY  = 1000;

-- Hover is fully opaque and rest sits just under it, which reads as a lift on hover
-- without the icon ever looking faded.
local ALPHA_HOVER = 1.0;
local ALPHA_REST  = 0.92;
local ALPHA_MUTED = 0.9;

-- Signatures, prototypes and config ids from Ashita's Config addon by atom0s:
-- https://github.com/AshitaXI/Ashita-v4beta/tree/main/addons/config
ffi.cdef[[
    typedef int32_t (__cdecl* get_config_value_t)(int32_t);
    typedef int32_t (__cdecl* set_config_value_t)(int32_t, int32_t);
]];

local CONFIG_MUSIC = 10;
local DEFAULT_VOLUME = 50;

local cfg = { get = nil, set = nil };

local default_settings = T{
    -- Negative means never placed. The screen size is unknown until drawing starts.
    x = -1,
    y = -1,
    restore = DEFAULT_VOLUME,
};

local state = {
    settings = nil,
    saveAt = nil,
    place = nil,
};

-- Hidden interface, cutscene or zoning. The render flags catch the last two, since the
-- player entity stops rendering for both: 0x200 is visible, 0x4000 is hidden.
local pInterfaceHidden = ashita.memory.find('FFXiMain.dll', 0, '8B4424046A016A0050B9????????E8????????F6D81BC040C3', 0, 0);

local function GetInterfaceHidden()
    if (pInterfaceHidden ~= 0) then
        local ptr = ashita.memory.read_uint32(pInterfaceHidden + 10);
        if (ptr ~= 0 and ashita.memory.read_uint8(ptr + 0xB4) == 1) then
            return true;
        end
    end

    local index = AshitaCore:GetMemoryManager():GetParty():GetMemberTargetIndex(0);
    if (index == 0) then
        return true;
    end

    local flags = AshitaCore:GetMemoryManager():GetEntity():GetRenderFlags0(index);
    return (bit.band(flags, 0x200) ~= 0x200) or (bit.band(flags, 0x4000) ~= 0);
end

-- Debounced, so a drag leaves one write behind rather than one per frame.
local function QueueSave()
    state.saveAt = ashita.time.get_tick() + SAVE_DELAY;
end

local function Volume()
    if (cfg.get == nil) then
        return 0;
    end
    return cfg.get(CONFIG_MUSIC);
end

local function Toggle()
    if (cfg.set == nil) or (state.settings == nil) then
        return;
    end

    local current = Volume();
    if (current > 0) then
        state.settings.restore = current;
        cfg.set(CONFIG_MUSIC, 0);
    else
        local back = state.settings.restore or DEFAULT_VOLUME;
        if (back <= 0) then
            back = DEFAULT_VOLUME;
        end
        cfg.set(CONFIG_MUSIC, back);
    end
    QueueSave();
end

-- Built on first draw rather than at load, since the d3d device is not reliably up
-- yet. A device that is not ready is transient, so retry a while before giving up.
local icon = nil;
local iconTries = 0;

local ICON_TRIES = 60;

-- Stays nil while there are retries left, so the next frame tries again. Only the
-- last attempt caches the failure, and only that one says anything.
local function GiveUpOnIcon()
    if (iconTries < ICON_TRIES) then
        return;
    end
    icon = false;
    print(chat.header(addon.name):append(chat.error('Could not load the music icon. Use /music to mute instead.')));
end

local function Icon()
    if (icon ~= nil) then
        return (icon ~= false) and icon or nil;
    end

    iconTries = iconTries + 1;

    local res = AshitaCore:GetResourceManager():GetStatusIconByIndex(ICON_STATUS);
    local device = d3d8.get_device();
    if (res == nil) or (res.Bitmap == nil) or (res.ImageSize == 0) or (device == nil) then
        GiveUpOnIcon();
        return nil;
    end

    local ptr = ffi.new('IDirect3DTexture8*[1]');
    local ok = C.D3DXCreateTextureFromFileInMemoryEx(
        device, res.Bitmap, res.ImageSize,
        0xFFFFFFFF, 0xFFFFFFFF, 1, 0,
        C.D3DFMT_A8R8G8B8, C.D3DPOOL_MANAGED,
        C.D3DX_DEFAULT, C.D3DX_DEFAULT, 0xFF000000,
        nil, nil, ptr);

    if (ok ~= C.S_OK) then
        GiveUpOnIcon();
        return nil;
    end

    icon = d3d8.gc_safe_release(ffi.cast('IDirect3DTexture8*', ptr[0]));
    return icon;
end

ashita.events.register('load', 'load_cb', function ()
    local get = ashita.memory.find('FFXiMain.dll', 0, '8B0D????????85C974??8B44240450E8????????C383C8FFC3', 0, 0);
    local set = ashita.memory.find('FFXiMain.dll', 0, '85C974??8B4424088B5424045052E8????????C383C8FFC3', -6, 0);

    if (get == 0) or (set == 0) then
        print(chat.header(addon.name):append(chat.error('Could not find the game\'s volume functions. Nothing will be drawn.')));
        return;
    end

    cfg.get = ffi.cast('get_config_value_t', get);
    cfg.set = ffi.cast('set_config_value_t', set);

    state.settings = settings.load(default_settings);

    -- Seeded from the live volume, so the first unmute knows the player's own setting.
    local current = Volume();
    if (current > 0) then
        state.settings.restore = current;
    end
end);

ashita.events.register('command', 'command_cb', function (e)
    local args = e.command:args();
    if (#args == 0) or (string.lower(args[1]) ~= '/music') then
        return;
    end
    e.blocked = true;
    Toggle();
end);

ashita.events.register('unload', 'unload_cb', function ()
    if (state.settings ~= nil) then
        settings.save();
    end
end);

settings.register('settings', 'settings_update', function (s)
    if (s ~= nil) then
        state.settings = s;
    end
end);

ashita.events.register('d3d_present', 'present_cb', function ()
    if (cfg.get == nil) or (state.settings == nil) then
        return;
    end

    if (state.saveAt ~= nil) and (ashita.time.get_tick() >= state.saveAt) then
        state.saveAt = nil;
        settings.save();
    end

    if GetInterfaceHidden() then
        return;
    end

    -- Ashita's own hide switches, so one addon can hide every addon's drawing.
    if (AshitaCore:GetFontManager():GetVisible() == false)
        or (AshitaCore:GetGuiManager():GetVisible() == false)
        or (AshitaCore:GetPrimitiveManager():GetVisible() == false) then
        return;
    end

    local gui = imgui.GetIO();

    -- Zero while minimized. Drawing on would center at a negative position and clamp the
    -- saved one to 0,0, losing where the icon was.
    if (gui.DisplaySize.x <= 0) or (gui.DisplaySize.y <= 0) then
        return;
    end

    local tex = Icon();
    if (tex == nil) then
        return;
    end

    local shift = (gui.KeyShift == true);

    if (state.settings.x < 0) or (state.settings.y < 0) then
        state.settings.x = math.floor((gui.DisplaySize.x * 0.5) - (ICON_SIZE * 0.5));
        state.settings.y = math.floor((gui.DisplaySize.y * 0.5) - (ICON_SIZE * 0.5));
        state.place = true;
        QueueSave();
    end

    local flags = bit.bor(
        ImGuiWindowFlags_NoTitleBar,
        ImGuiWindowFlags_NoResize,
        ImGuiWindowFlags_NoScrollbar,
        ImGuiWindowFlags_NoCollapse,
        ImGuiWindowFlags_NoBackground,
        ImGuiWindowFlags_NoSavedSettings,
        ImGuiWindowFlags_NoFocusOnAppearing,
        ImGuiWindowFlags_NoNav,
        ImGuiWindowFlags_AlwaysAutoResize);

    -- Held unless shift is down, so a stray click can never drag it away.
    if (not shift) then
        flags = bit.bor(flags, ImGuiWindowFlags_NoMove);
    end

    -- Always only when there is a deliberate move to make. Forcing it every frame put
    -- the icon back where it started next frame, so a drag never got anywhere.
    if state.place then
        state.place = nil;
        imgui.SetNextWindowPos({ state.settings.x, state.settings.y }, ImGuiCond_Always);
    else
        imgui.SetNextWindowPos({ state.settings.x, state.settings.y }, ImGuiCond_Appearing);
    end

    if imgui.Begin('##musictoggle', nil, flags) then
        -- A Dummy while shift is down. ImGui only moves a window from a spot that is
        -- not an item, and a button covering it swallows every drag.
        if shift then
            imgui.Dummy({ ICON_SIZE, ICON_SIZE });
        else
            imgui.InvisibleButton('##musictogglebtn', { ICON_SIZE, ICON_SIZE });
        end

        local hovered = imgui.IsItemHovered();
        if (not shift) and imgui.IsItemClicked(0) then
            Toggle();
        end

        local muted = (Volume() <= 0);
        local minX, minY = imgui.GetItemRectMin();
        local dl = imgui.GetWindowDrawList();

        local tint;
        if muted then
            -- XIUI's empty inventory slot color, so a muted icon matches the dark dots.
            tint = imgui.GetColorU32({ 0.0, 0.07, 0.17, hovered and ALPHA_HOVER or ALPHA_MUTED });
        else
            tint = imgui.GetColorU32({ 1.0, 1.0, 1.0, hovered and ALPHA_HOVER or ALPHA_REST });
        end

        -- Draw list rather than imgui.Image, which lost its tint argument in ImGui 1.92.
        dl:AddImage(tonumber(ffi.cast('uint32_t', tex)),
            { minX, minY },
            { minX + ICON_SIZE, minY + ICON_SIZE },
            { 0, 0 }, { 1, 1 }, tint);

        -- Clamped to the viewport. Dragged past an edge the icon is gone, and with no
        -- commands there is nothing to type to get it back.
        local px, py = imgui.GetWindowPos();
        local cx = math.max(0, math.min(px, gui.DisplaySize.x - ICON_SIZE));
        local cy = math.max(0, math.min(py, gui.DisplaySize.y - ICON_SIZE));

        if (cx ~= px) or (cy ~= py) then
            state.place = true;
        end

        if (cx ~= state.settings.x) or (cy ~= state.settings.y) then
            state.settings.x = cx;
            state.settings.y = cy;
            QueueSave();
        end
    end

    imgui.End();
end);