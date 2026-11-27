module 'aux.core.shortcut'

local T = require 'T'
local aux = require 'aux'
local info = require 'aux.util.info'

do
    local orig = SetItemRef
    _G.SetItemRef = T.vararg-function(arg)
        if arg[3] ~= 'RightButton' or not aux.index(aux.get_tab(), 'CLICK_LINK') or not strfind(arg[1], '^item:%d+') then
            return orig(unpack(arg))
        end
        local _, _, item_id, _, suffix_id = strfind(arg[1], '^item:(%d+):?(%d*):?(%d*)')
        item_id, suffix_id = tonumber(item_id), tonumber(suffix_id) or 0
        local item_info = item_id and info.item(item_id, suffix_id)
        if not item_info then return orig(unpack(arg)) end
        return aux.get_tab().CLICK_LINK({
            name=item_info.name,
            texture=item_info.texture,
            item_id=item_id,
            suffix_id=suffix_id,
            item_key=item_id .. ':' .. suffix_id,
        })
    end
end

do
    local orig = UseContainerItem
    _G.UseContainerItem = T.vararg-function(arg)
        if aux.modified() or not aux.get_tab() then
            return orig(unpack(arg))
        end
        local item_info = info.container_item(arg[1], arg[2])
        if item_info and aux.get_tab().USE_ITEM then
            aux.get_tab().USE_ITEM(item_info)
        end
    end
end