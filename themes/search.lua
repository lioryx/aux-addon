module 'aux.tabs.search'
local aux=require 'aux'
local gui=require 'aux.gui'
local media=require 'aux.forever.media'
local W=require 'aux.forever.widgets'
local info=require 'aux.util.info'
local scan=require 'aux.core.scan'
local scan_util=require 'aux.util.scan'
local L=require('aux.locale').t
local ui
local records={}
local scan_id, locate_id, generation, selection_version=0,0,0,0
local detail_key, favorite_key, order_key, direct_item
local order_qty, qty_updating=1,false
local buy_queue
local active, incomplete, truncated, advanced=false,false,false,false
local category={}
local last_query, next_page, current_page, page_start_count, page_finished
local sort_column, sort_reverse=1,false
local groups={}

local function invalidate()
    selection_version=selection_version+1
    buy_queue=nil
    scan.abort(locate_id);locate_id=0
    if ui and ui.buy then ui.buy:Disable() end
end
local function stop_scan()
    generation=generation+1
    scan.abort(scan_id);scan_id=0
    if active then
        incomplete=true
        if not page_finished and page_start_count then
            while getn(records)>page_start_count do tremove(records) end
        end
        next_page=(current_page or 0)+(page_finished and 1 or 0)
    end
    active=false
end
local function favorite_data()
    aux.realm_data.forever_favorites=aux.realm_data.forever_favorites or {}
    return aux.realm_data.forever_favorites
end
local function favorite(record)
    local data=favorite_data()
    if data[record.item_key] then data[record.item_key]=nil else
        local base=info.item(record.item_id)
        data[record.item_key]={item_key=record.item_key,item_id=record.item_id,name=record.name,query=base and base.name or record.name,link=record.link,texture=record.texture}
    end
end
local function shortcut(record)
    if IsShiftKeyDown() and ChatFrameEditBox:IsVisible() then ChatFrameEditBox:Insert(record.link);return true end
    if IsControlKeyDown() then DressUpItemLink(record.link);return true end
end
local function remove_record(record)
    for i,r in ipairs(records) do if r==record then tremove(records,i);break end end
end
local function gear_level(record)
    if not record or not record.slot or record.slot=='' then return nil end
    return record.level or 0
end
local function gear_level_text(record)
    local level=gear_level(record)
    if not level then return '' end
    if UnitLevel('player')<level then return aux.color.red(level) end
    return level
end
local function auction_qty(r)
    local q=r.aux_quantity or r.count or 1
    if q<1 then return 1 end
    return q
end
local function unit_key(r)
    local unit=r.unit_buyout_price
    if not unit or unit<=0 then unit=r.buyout_price/auction_qty(r) end
    return aux.round(unit)
end
-- Whole auctions only. Prefer more items, then less copper, then fewer auctions.
-- Same stack and price keep the earlier rows. DP_WINDOW is the exact tail solved after a forced cheap prefix.
local DP_WINDOW=200
local function purchase_gcd(a,b)
    while b~=0 do a,b=b,mod(a,b) end
    return a
end
local function purchase_sum(pool)
    local total=0
    for i=1,getn(pool) do total=total+pool[i].q end
    return total
end
local function purchase_forms_all(pool,target)
    if target<=0 then return true end
    local qs={}
    for i=1,getn(pool) do qs[i]=pool[i].q end
    table.sort(qs,function(a,b) return a<b end)
    local reach=0
    for i=1,getn(qs) do
        if qs[i]>reach+1 then return false end
        reach=reach+qs[i]
        if reach>=target then return true end
    end
    return reach>=target
end
local function purchase_cap(pool,target)
    local by_q,sizes={},{}
    for i=1,getn(pool) do
        local e=pool[i]
        local list=by_q[e.q]
        if not list then list={};by_q[e.q]=list;tinsert(sizes,e.q) end
        tinsert(list,e)
    end
    local capped={}
    for si=1,getn(sizes) do
        local sq=sizes[si]
        local list=by_q[sq]
        table.sort(list,function(a,b)
            if a.c~=b.c then return a.c<b.c end
            return a.pos<b.pos
        end)
        local keep=math.floor(target/sq)
        if keep>getn(list) then keep=getn(list) end
        for i=1,keep do tinsert(capped,list[i]) end
    end
    return capped
end
local function purchase_select(pool,target)
    local picked={}
    if target<=0 or getn(pool)==0 then return picked end
    local sq,same=pool[1].q,true
    for i=2,getn(pool) do
        if pool[i].q~=sq then same=false break end
    end
    if same then
        table.sort(pool,function(a,b)
            if a.c~=b.c then return a.c<b.c end
            return a.pos<b.pos
        end)
        local k=math.floor(target/sq)
        if k>getn(pool) then k=getn(pool) end
        for i=1,k do picked[i]=pool[i] end
        return picked
    end
    table.sort(pool,function(a,b)
        if a.q~=b.q then return a.q<b.q end
        if a.c~=b.c then return a.c<b.c end
        return a.pos<b.pos
    end)
    local groups,group={},nil
    for i=1,getn(pool) do
        local e=pool[i]
        if not group or group.q~=e.q or group.c~=e.c then
            group={q=e.q,c=e.c,members={}}
            tinsert(groups,group)
        end
        tinsert(group.members,e)
    end
    local bundles={}
    for gi=1,getn(groups) do
        local g=groups[gi]
        local left,step=getn(g.members),1
        while left>0 do
            local take=step
            if take>left then take=left end
            tinsert(bundles,{gi=gi,k=take,w=take*g.q,c=take*g.c,pos=g.members[1].pos})
            left=left-take
            step=step*2
        end
    end
    table.sort(bundles,function(a,b)
        local ac,bc=a.c*b.w,b.c*a.w
        if ac~=bc then return ac<bc end
        if a.pos~=b.pos then return a.pos<b.pos end
        return a.w<b.w
    end)
    local dp_cost,dp_cnt,dp_node={},{},{}
    local node_prev,node_bundle={},{}
    local node_n,best_cost=0,nil
    dp_cost[0],dp_cnt[0],dp_node[0]=0,0,0
    for s=1,target do dp_cost[s],dp_cnt[s],dp_node[s]=-1,0,0 end
    for bi=1,getn(bundles) do
        local b=bundles[bi]
        local w,c,k=b.w,b.c,b.k
        local skip=w>target or (best_cost and (c>best_cost or (c==best_cost and w~=target)))
        if not skip then
            for s=target-w,0,-1 do
                local base=dp_cost[s]
                if base>=0 then
                    local ns,nc,nn=s+w,base+c,dp_cnt[s]+k
                    if not (best_cost and ns<target and nc>=best_cost) then
                        local cur=dp_cost[ns]
                        if cur<0 or nc<cur or (nc==cur and nn<dp_cnt[ns]) then
                            node_n=node_n+1
                            node_prev[node_n]=dp_node[s]
                            node_bundle[node_n]=bi
                            dp_cost[ns],dp_cnt[ns],dp_node[ns]=nc,nn,node_n
                            if ns==target and (not best_cost or nc<best_cost) then best_cost=nc end
                        end
                    end
                end
            end
        end
    end
    local best_s=0
    for s=target,1,-1 do
        if dp_cost[s]>=0 then best_s=s break end
    end
    local used,node={},dp_node[best_s]
    while node~=0 do
        local b=bundles[node_bundle[node]]
        used[b.gi]=(used[b.gi] or 0)+b.k
        node=node_prev[node]
    end
    for gi=1,getn(groups) do
        local k=used[gi]
        local members=groups[gi].members
        if k and k>0 then
            if k>getn(members) then k=getn(members) end
            for i=1,k do tinsert(picked,members[i]) end
        end
    end
    return picked
end
local function plan_purchase(item_records,want)
    want=math.floor(tonumber(want) or 0)
    if want<0 then want=0 end
    local auctions={}
    for _,r in ipairs(item_records) do
        if not info.is_player(r.owner) and (r.buyout_price or 0)>0 then tinsert(auctions,r) end
    end
    table.sort(auctions,function(a,b)
        local ap,bp=unit_key(a),unit_key(b)
        if ap~=bp then return ap<bp end
        local aq,bq=auction_qty(a),auction_qty(b)
        if aq~=bq then return aq<bq end
        return (a.buyout_price or 0)<(b.buyout_price or 0)
    end)
    local buyable=0
    for i=1,getn(auctions) do buyable=buyable+auction_qty(auctions[i]) end
    local function finish(chosen)
        local cost,marginal=0,nil
        for i=1,getn(chosen) do
            local r=chosen[i]
            cost=cost+(r.buyout_price or 0)
            local u=unit_key(r)
            if not marginal or u>marginal then marginal=u end
        end
        return auctions,marginal,cost,chosen,cost,buyable
    end
    if want>buyable then want=buyable end
    if want==0 then return finish({}) end
    local entries={}
    for i=1,getn(auctions) do
        local q=auction_qty(auctions[i])
        if q<=want then tinsert(entries,{rec=auctions[i],q=q,c=auctions[i].buyout_price,pos=i}) end
    end
    if getn(entries)==0 or purchase_sum(entries)<=want then
        local chosen={}
        for i=1,getn(entries) do chosen[i]=entries[i].rec end
        return finish(chosen)
    end
    local g=entries[1].q
    for i=2,getn(entries) do g=purchase_gcd(g,entries[i].q) end
    if g<1 then g=1 end
    local target=math.floor(want/g)
    for i=1,getn(entries) do entries[i].q=math.floor(entries[i].q/g) end
    local pool=purchase_cap(entries,target)
    if purchase_sum(pool)<=target then
        local chosen,pos={},{}
        for i=1,getn(pool) do chosen[i]=pool[i].rec;pos[pool[i].rec]=pool[i].pos end
        table.sort(chosen,function(a,b) return pos[a]<pos[b] end)
        return finish(chosen)
    end
    local max_sq=0
    for i=1,getn(pool) do if pool[i].q>max_sq then max_sq=pool[i].q end end
    local window=DP_WINDOW
    if max_sq*2>window then window=max_sq*2 end
    local locked={}
    while target>window do
        if getn(pool)==0 or not purchase_forms_all(pool,target) then break end
        local best=pool[1]
        for i=2,getn(pool) do
            local e=pool[i]
            if e.c*best.q<best.c*e.q then best=e end
        end
        local group,mixed={},false
        for i=1,getn(pool) do
            local e=pool[i]
            if e.q==best.q and e.c==best.c then tinsert(group,e)
            elseif e.c*best.q==best.c*e.q then mixed=true break end
        end
        local oq=purchase_sum(pool)-getn(group)*best.q
        local need=target-oq
        local kmin=math.floor(need/best.q)
        if mod(need,best.q)~=0 then kmin=kmin+1 end
        if mixed or oq>=target or kmin<1 or kmin>getn(group) or kmin*best.q>target then break end
        table.sort(group,function(a,b) return a.pos<b.pos end)
        local drop={}
        for i=1,kmin do drop[group[i]]=true;tinsert(locked,group[i]) end
        local kept={}
        for i=1,getn(pool) do if not drop[pool[i]] then tinsert(kept,pool[i]) end end
        pool,target=kept,target-kmin*best.q
    end
    pool=purchase_cap(pool,target)
    local picked
    if target<=0 then picked={}
    elseif purchase_sum(pool)<=target then picked=pool
    else picked=purchase_select(pool,target) end
    for i=1,getn(picked) do tinsert(locked,picked[i]) end
    table.sort(locked,function(a,b) return a.pos<b.pos end)
    local chosen={}
    for i=1,getn(locked) do chosen[i]=locked[i].rec end
    return finish(chosen)
end
local render
local function qty_enabled(enabled)
    ui.qty:EnableMouse(enabled)
    ui.qty:SetAlpha(enabled and 1 or .5)
    if not enabled then ui.qty:ClearFocus() end
end
local function buy_next()
    if not buy_queue or getn(buy_queue)==0 then
        buy_queue=nil
        if ui and ui.root:IsVisible() then render() end
        return
    end
    local record=buy_queue[1]
    local version=selection_version
    local function alive() return version==selection_version and buy_queue and ui.root:IsVisible() end
    locate_id=scan_util.find(record,ui.status,
        function()
            if not alive() then return end
            buy_queue=nil;render()
        end,
        function()
            if not alive() then return end
            remove_record(record);buy_queue=nil;ui.status:set_text(L'Auction not found');render()
        end,
        function(index)
            if not alive() then return end
            local amount=record.buyout_price or 0
            if amount<=0 or GetMoney()<amount then buy_queue=nil;ui.status:set_text(L'Not enough money');render();return end
            aux.place_bid('list',index,amount,function()
                remove_record(record)
                if not alive() then if ui.root:IsVisible() then render() end;return end
                tremove(buy_queue,1);buy_next()
            end)
        end)
end
local function start_buy()
    if buy_queue or aux.bid_in_progress() or not detail_key then return end
    local g=groups[detail_key]
    if not g then return end
    local _,_,_,chosen,cost=plan_purchase(g.records,order_qty)
    if getn(chosen)==0 then return end
    if GetMoney()<cost then ui.status:set_text(L'Not enough money');return end
    stop_scan()
    buy_queue=chosen
    ui.qty:ClearFocus();ui.buy:Disable()
    buy_next()
end
render=function()
    if not ui then return end
    groups={}
    for _,r in ipairs(records) do
        local g=groups[r.item_key]
        if not g then g={record=r,count=0,buy_count=0,records={}};groups[r.item_key]=g end
        tinsert(g.records,r)
        if not info.is_player(r.owner) then
            g.count=g.count+(r.count or 1)
            if r.buyout_price>0 then
                local unit=r.buyout_price/(r.count or 1)
                g.price=math.min(g.price or unit,unit)
                g.buy_count=g.buy_count+(r.count or 1)
            end
        end
    end
    if direct_item and not detail_key and direct_item.plain then
        local want=strlower(direct_item.plain)
        for key,g in pairs(groups) do
            if g.record and g.record.name and strlower(g.record.name)==want and (not direct_item.key or key==direct_item.key) then
                detail_key=key;direct_item.key=key;break
            end
        end
    end
    if direct_item and detail_key and order_key~=detail_key then
        order_key=detail_key;order_qty=1
        if ui.qty then qty_updating=true;ui.qty:SetText('1');qty_updating=false end
    end
    local rows={}
    if detail_key then
        local g=groups[detail_key]
        if g then
            local listings,marginal,total,chosen,_,buyable=plan_purchase(g.records,order_qty)
            local picked={}
            for _,r in ipairs(chosen) do picked[r]=true end
            ui.item_name:SetText(g.record.link)
            ui.icon:SetTexture(g.record.texture)
            ui.available:SetText(L'Buyable quantity: '..buyable)
            media.set_icon(ui.favorite,favorite_data()[detail_key] and 'star-on' or 'star-off')
            ui.unit_price:SetValue(marginal or 0)
            ui.total_price:SetValue(total or 0)
            for _,r in ipairs(listings) do tinsert(rows,{link=r.link,used=picked[r],cells={{money=unit_key(r)},auction_qty(r)}}) end
            qty_enabled(not buy_queue)
            if buy_queue or aux.bid_in_progress() or getn(chosen)==0 then ui.buy:Disable() else ui.buy:Enable() end
        else
            local shown=direct_item and direct_item.key==detail_key and direct_item
            media.set_icon(ui.favorite,favorite_data()[detail_key] and 'star-on' or 'star-off')
            ui.item_name:SetText(shown and shown.name or L'No items found')
            ui.available:SetText(shown and L'Buyable quantity: 0' or '')
            ui.icon:SetTexture(shown and shown.texture or nil)
            ui.unit_price:SetValue(0);ui.total_price:SetValue(0);qty_enabled(true);ui.buy:Disable()
        end
        ui.prices:SetData(rows);ui.summary:Hide();ui.detail:Show()
    else
        for key,g in pairs(groups) do
            if g.count>0 then
                tinsert(rows,{group=g,key=key,link=g.record.link,icon={texture=g.record.texture,column=2},cells={g.price and {money=g.price} or L'Bid only',g.record.link,gear_level_text(g.record),g.count}})
            end
        end
        table.sort(rows,function(a,b)
            local x,y
            if sort_column==2 then x,y=a.group.record.name,b.group.record.name
            elseif sort_column==3 then x,y=gear_level(a.group.record) or -1,gear_level(b.group.record) or -1
            elseif sort_column==4 then x,y=a.group.count,b.group.count
            else x,y=a.group.price or aux.huge,b.group.price or aux.huge end
            if x==y then return a.key<b.key end
            if sort_reverse then return x>y end
            return x<y
        end)
        ui.summary:SetData(rows);ui.detail:Hide();ui.summary:Show()
    end
    ui.empty:SetText(not detail_key and getn(rows)==0 and (active and L'Scanning auctions...' or L'No items found') or '')
    if active then ui.search:SetText(L'Pause') else ui.search:SetText(L'Search') end
    if incomplete and last_query and not truncated then ui.resume:Show() else ui.resume:Hide() end
    ui.scope:SetText(truncated and L'Result limit reached: showing scanned auctions only' or (active or incomplete) and L'Scanned results only' or '')
end
local function run_query(query,resume,stay)
    stop_scan();invalidate();ui.favorites:Hide();ui.results:Show()
    if not resume then records={};if not stay then direct_item=nil;detail_key=nil end;next_page=0;truncated=false;ui.summary.offset=0 end
    last_query=query;incomplete=false;active=true
    local token=generation
    local request={blizzard_query=aux.copy(query.blizzard_query),validator=query.validator}
    request.blizzard_query.first_page=resume and next_page or 0
    current_page=request.blizzard_query.first_page;page_finished=false;page_start_count=getn(records)
    scan_id=scan.start{
        type='list',ignore_owner=false,queries={request},
        on_page_loaded=function(page,total)
            if token~=generation then return end
            current_page=request.blizzard_query.first_page+page-1;page_start_count=getn(records);page_finished=false
            ui.status:update_status(page/math.max(1,total),0)
            ui.status:set_text(format(L'Scanning Page %d / %d',page,total))
        end,
        on_auction=function(r)
            if token~=generation then return end
            if getn(records)<2000 then tinsert(records,r) else truncated=true;scan.stop() end
        end,
        on_page_scanned=function() if token==generation then page_finished=true;render() end end,
        on_complete=function()
            if token~=generation then return end
            active=false;incomplete=truncated;ui.status:update_status(1,1);ui.status:set_text(L'Scan complete');render()
        end,
        on_abort=function() if token==generation then active=false;incomplete=true;render() end end
    }
    render()
end
local function search()
    if active then stop_scan();ui.status:set_text(L'Scan paused');render();return end
    local minlevel,maxlevel=tonumber(ui.min:GetText()),tonumber(ui.max:GetText())
    if minlevel and maxlevel and minlevel>maxlevel then ui.status:set_text(L'Invalid level range');return end
    local qualities={}
    for q,c in pairs(ui.qualities) do qualities[q]=c:GetChecked() and true or false end
    local key=favorite_key
    local query={blizzard_query={name=ui.keyword:GetText(),class=category.class,subclass=category.subclass,slot=category.slot,min_level=minlevel,max_level=maxlevel,usable=ui.usable:GetChecked() and true or nil},
        validator=function(r) return qualities[r.quality] and (not key or key==r.item_key) end}
    ui.popup:Hide();run_query(query)
end
local function show_favorites()
    stop_scan();invalidate();ui.results:Hide();ui.favorites:Show()
    local rows={}
    for key,r in pairs(favorite_data()) do tinsert(rows,{record=r,cells={r.link or r.name},link=r.link,icon={texture=r.texture,column=1}}) end
    table.sort(rows,function(a,b) return a.record.name<b.record.name end)
    ui.favorite_list:SetData(rows)
    ui.tip:SetText(getn(rows)==0 and L'Right-click an item to favorite it. Favorites appear here when you open the auction house.' or '')
end
local function categories()
    local rows={{cells={ALL},value={}}}
    for c,name in ipairs({GetAuctionItemClasses()}) do
        tinsert(rows,{cells={name},value={class=c}})
        if category.class==c then
            for s,sub in ipairs({GetAuctionItemSubClasses(c)}) do
                tinsert(rows,{cells={sub},indent=12,value={class=c,subclass=s}})
                if category.subclass==s then
                    for k,slot in ipairs({GetAuctionInvTypes(c==2 and 2 or 0,s)}) do
                        tinsert(rows,{cells={_G[slot] or slot},indent=24,value={class=c,subclass=s,slot=k}})
                    end
                end
            end
        end
    end
    ui.categories:SetData(rows)
end
function forever_advanced(enable)
    if not ui then return end
    stop_scan();invalidate();scan_abort_advanced();advanced=enable and true or false
    if advanced then ui.root:Hide();frame:Show();ui.advanced_back:Show();update_search_listings();update_filter_display()
    else frame:Hide();ui.advanced_back:Hide();ui.root:Show();render() end
end
function forever_open()
    scan_abort_advanced()
    advanced=false;frame:Hide();ui.advanced_back:Hide();ui.root:Show();show_favorites()
end
function forever_close()
    if not ui then return end
    stop_scan();invalidate();scan_abort_advanced();ui.root:Hide();ui.advanced_back:Hide();ui.popup:Hide();frame:Hide()
end
function forever_item_search(item)
    forever_advanced(false)
    category={};favorite_key=nil;categories()
    local name=item.name
    local item_id=item.item_id or name and info.item_id(name)
    if item_id then
        local base=info.item(item_id)
        if base then name=base.name end
    end
    ui.keyword:SetText(name or '')
    local target=item.item_key or item.key
    if not target and item_id then target=item_id..':'..(item.suffix_id or 0) end
    local exact=item_id and scan_util.item_query(item_id)
    local query
    if exact then
        query={blizzard_query=exact.blizzard_query,validator=function(r)
            if target and r.item_key~=target then return end
            return exact.validator(r)
        end}
    else
        query={blizzard_query={name=name or ''},validator=function(r)
            if target and r.item_key~=target then return end
            local base=info.item(r.item_id)
            return base and name and strlower(base.name)==strlower(name)
        end}
    end
    direct_item={key=target,name=item.link or item.name or name,texture=item.texture,plain=name}
    detail_key=target
    if target and order_key~=target then
        order_key=target;order_qty=1
        if ui.qty then qty_updating=true;ui.qty:SetText('1');qty_updating=false end
    end
    run_query(query,false,true)
end
function aux.handle.CLOSE() if gui.is_forever() then forever_close() end end
local function open_item(key)
    invalidate();direct_item=nil
    if order_key~=key then
        order_key=key;order_qty=1
        if ui.qty then qty_updating=true;ui.qty:SetText('1');qty_updating=false end
    end
    detail_key=key;render()
end
function aux.handle.INIT_UI()
    if not gui.is_forever() then return end
    ui={qualities={}}
    local root=CreateFrame('Frame',nil,gui.page_parent());root:SetAllPoints();ui.root=root
    root:SetScript('OnHide',function() ui.popup:Hide() end)
    root:SetScript('OnUpdate',function()
        if aux.bid_in_progress() or buy_queue then ui.buy:Disable() end
    end)
    ui.keyword=W.input(root,300);ui.keyword:SetPoint('TOPLEFT',240,-7);ui.keyword:SetScript('OnEnterPressed',search)
    ui.keyword:SetTextInsets(26,8,2,2)
    local glass=ui.keyword:CreateTexture(nil,'OVERLAY');glass:SetTexture(media.path('search'));gui.set_size(glass,16,16);glass:SetPoint('LEFT',6,0)
    local placeholder=W.text(ui.keyword,L'Search',14);placeholder:SetTextColor(.5,.48,.44);placeholder:SetPoint('LEFT',26,0)
    ui.keyword:SetScript('OnTextChanged',function() if this.forever_focused then favorite_key=nil end;if this:GetText()=='' then placeholder:Show() else placeholder:Hide() end end)
    ui.search=W.button(root,L'Search',150,search);ui.search:SetPoint('TOPRIGHT',-5,-5)
    ui.filter=W.tab_button(root,L'Filters',125,function() if ui.popup:IsShown() then ui.popup:Hide() else ui.popup:Show() end end)
    ui.filter:SetPoint('RIGHT',ui.search,'LEFT',-8,0)
    ui.star=W.icon_button(root,'star-on',28,show_favorites);ui.star:SetPoint('RIGHT',ui.keyword,'LEFT',-12,0)
    local adv=W.tab_button(root,L'Advanced',100,function() forever_advanced(true) end);adv:SetPoint('TOPLEFT',68,-5)
    ui.advanced_back=W.button(frame,L'Back to browse',130,function() forever_advanced(false) end)
    ui.advanced_back:SetPoint('TOPRIGHT',aux.frame,'TOPRIGHT',-54,-40);ui.advanced_back:Hide()
    local sidebar=W.panel(root);sidebar:SetPoint('TOPLEFT',0,-43);sidebar:SetPoint('BOTTOMLEFT',0,0);sidebar:SetWidth(190)
    ui.categories=W.list(sidebar,{{name=L'Item Class',width=1}},function(row)
        category=row.value;favorite_key=nil;categories()
    end,{headers=false});ui.categories:SetPoint('TOPLEFT',4,-3);ui.categories:SetPoint('BOTTOMRIGHT',-4,3)
    ui.categories.selected=function(row) return row.value.class==category.class and (not row.value.subclass or row.value.subclass==category.subclass and (not row.value.slot or row.value.slot==category.slot)) end
    local results=W.panel(root);results:SetPoint('TOPLEFT',198,-43);results:SetPoint('BOTTOMRIGHT',0,0);ui.results=results
    ui.empty=W.text(results,'',16);ui.empty:SetPoint('TOP',0,-110)
    ui.summary=W.list(results,{{name=L'Price',width=.22},{name=L'Name',width=.52},{name=L'Lvl',width=.12,align='CENTER'},{name=L'Available',width=.14,align='CENTER'}},function(row,button)
        if shortcut(row.group.record) then return end
        if button=='RightButton' then favorite(row.group.record);render();return end
        open_item(row.key)
    end);ui.summary:SetPoint('TOPLEFT',6,-5);ui.summary:SetPoint('BOTTOMRIGHT',-6,5)
    ui.summary.sort_column=1
    ui.summary.sort=function(column) if sort_column==column then sort_reverse=not sort_reverse else sort_column=column;sort_reverse=false end;render() end
    ui.detail=CreateFrame('Frame',nil,results);ui.detail:SetAllPoints()
    local back=W.button(ui.detail,L'Back',90,function() invalidate();detail_key=nil;direct_item=nil;render() end);back:SetPoint('TOPLEFT',8,-8)
    local refresh=W.icon_button(ui.detail,'refresh',28,function() if last_query then run_query(last_query,false,true) end end);refresh:SetPoint('TOPRIGHT',-8,-8)
    ui.available=W.text(ui.detail,'',14);ui.available:SetPoint('RIGHT',refresh,'LEFT',-10,0)
    ui.prices=W.list(ui.detail,{{name='',width=.66,align='LEFT',money='LEFT'},{name='',width=.34,align='RIGHT'}},function(row,button)
        local g=groups[detail_key]
        if not g then return end
        if shortcut(g.record) then return end
        if button=='RightButton' then favorite(g.record);render() end
    end,{headers=false})
    ui.prices:SetPoint('TOPRIGHT',-4,-46);ui.prices:SetPoint('BOTTOMRIGHT',-4,6);ui.prices:SetWidth(300)
    ui.prices.selected=function(row) return row.used end
    local form=CreateFrame('Frame',nil,ui.detail)
    form:SetPoint('TOPLEFT',4,-46);form:SetPoint('BOTTOMLEFT',4,6);form:SetPoint('RIGHT',ui.prices,'LEFT',-6,0)
    ui.icon=form:CreateTexture(nil,'ARTWORK');gui.set_size(ui.icon,48,48);ui.icon:SetPoint('TOPLEFT',48,-8)
    ui.favorite=W.icon_button(form,'star-off',28,function() if groups[detail_key] then favorite(groups[detail_key].record);render() end end)
    ui.favorite:SetPoint('TOPRIGHT',-4,-18)
    ui.item_name=W.text(form,'',18);ui.item_name:SetHeight(48);ui.item_name:SetJustifyV('CENTER')
    ui.item_name:SetPoint('LEFT',ui.icon,'RIGHT',12,0);ui.item_name:SetPoint('RIGHT',ui.favorite,'LEFT',-8,0)
    local fields=CreateFrame('Frame',nil,form);fields:SetWidth(300);fields:SetHeight(230);fields:SetPoint('TOP',0,-96)
    local function price_label(text)
        local label=W.text(fields,text,16);label:SetWidth(96);label:SetHeight(24);label:SetJustifyH('RIGHT');return label
    end
    local qty_label=price_label(L'Quantity');qty_label:SetPoint('TOPLEFT',0,0)
    ui.qty=W.input(fields,160);ui.qty:SetPoint('LEFT',qty_label,'RIGHT',14,0);ui.qty:SetJustifyH('CENTER');ui.qty:SetNumeric(true);ui.qty:SetMaxLetters(6);ui.qty:SetText('1')
    ui.qty:SetScript('OnEnterPressed',function() this:ClearFocus() end)
    ui.qty:SetScript('OnTextChanged',function() if qty_updating then return end;order_qty=tonumber(this:GetText()) or 0;render() end)
    local unit_label=price_label(L'Unit price');unit_label:SetPoint('TOPLEFT',qty_label,'BOTTOMLEFT',0,-26)
    ui.unit_price=W.amount(fields);ui.unit_price:SetPoint('LEFT',unit_label,'RIGHT',14,0)
    local total_label=price_label(L'Total price');total_label:SetPoint('TOPLEFT',unit_label,'BOTTOMLEFT',0,-26)
    ui.total_price=W.amount(fields);ui.total_price:SetPoint('LEFT',total_label,'RIGHT',14,0)
    ui.buy=W.button(fields,L'Buy',200,start_buy);ui.buy:SetPoint('TOP',fields,'TOP',0,-164);ui.buy:Disable()
    ui.status=gui.status_bar(root);ui.status:SetPoint('BOTTOMLEFT',198,-30);gui.set_size(ui.status,300,24)
    ui.resume=W.button(root,L'Resume',100,function() if last_query then run_query(last_query,true) end end);ui.resume:SetPoint('BOTTOMRIGHT',-38,-30);ui.resume:Hide()
    ui.scope=W.text(root,'',12);ui.scope:SetPoint('BOTTOMLEFT',510,-30);ui.scope:SetPoint('BOTTOMRIGHT',ui.resume,'BOTTOMLEFT',-8,0);ui.scope:SetHeight(24);ui.scope:SetJustifyH('RIGHT')
    ui.favorites=W.panel(root);ui.favorites:SetAllPoints(results)
    ui.favorite_list=W.list(ui.favorites,{{name=L'Favorite items',width=1}},function(row,button)
        if button=='RightButton' then favorite_data()[row.record.item_key]=nil;show_favorites();return end
        category={};categories();ui.keyword:SetText(row.record.query or row.record.name);favorite_key=row.record.item_key;search()
    end);ui.favorite_list:SetPoint('TOPLEFT',6,-5);ui.favorite_list:SetPoint('BOTTOMRIGHT',-6,5)
    ui.tip=W.text(ui.favorites,'',16);ui.tip:SetPoint('TOPLEFT',30,-100);ui.tip:SetPoint('TOPRIGHT',-30,-100);ui.tip:SetJustifyH('CENTER')
    ui.popup=W.panel(root);ui.popup:SetFrameStrata('DIALOG');gui.set_size(ui.popup,250,330);ui.popup:SetPoint('TOPRIGHT',ui.filter,'BOTTOMRIGHT',0,-5)
    local label=W.text(ui.popup,L'Level Range');label:SetPoint('TOPLEFT',16,-15)
    ui.min=W.input(ui.popup,80);ui.min:SetNumeric(true);ui.min:SetMaxLetters(3);ui.min:SetPoint('TOPLEFT',20,-42)
    ui.max=W.input(ui.popup,80);ui.max:SetNumeric(true);ui.max:SetMaxLetters(3);ui.max:SetPoint('LEFT',ui.min,'RIGHT',20,0)
    ui.usable=W.check(ui.popup,L'Usable',function() end);ui.usable:SetPoint('TOPLEFT',14,-77)
    for q=0,6 do local c=W.check(ui.popup,_G['ITEM_QUALITY'..q..'_DESC'] or tostring(q),function() end);c:SetPoint('TOPLEFT',14,-110-q*25);c:SetChecked(true);local color=ITEM_QUALITY_COLORS[q];if color then c.label:SetTextColor(color.r,color.g,color.b) end;ui.qualities[q]=c end
    local done=W.button(ui.popup,L'Close',90,function() ui.popup:Hide() end);done:SetPoint('BOTTOMRIGHT',-10,10)
    ui.popup:Hide();categories();root:Hide()
end

function M.forever_search_item(item) return forever_item_search(item) end
