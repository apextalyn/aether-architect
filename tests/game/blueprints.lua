local P=require("__MOD__/scripts/pipeline")
local Layout=require("__MOD__/scripts/layout")
local Supply=require("__MOD__/scripts/supply")
local locale=__LOCALE__
local screenshot_profile=__SCREENSHOT_PROFILE__
local expected_ui_scale=__UI_SCALE__
local graphical=locale~=nil
local report={status="running",engine=script.active_mods.base,cases={},space_age=script.active_mods["space-age"]}
local function write() helpers.write_file("blueprints.json",helpers.table_to_json(report),false) end
local dirs={[0]={0,1},[4]={-1,0},[8]={0,-1},[12]={1,0}} -- outward, opposite the feed
local cases={{"chemical-classic","classic","chemical-science-pack",100},
  {"chemical-compact","compact","chemical-science-pack",100},
  {"fallback","compact-p4fail","advanced-circuit",60},
  {"items-classic","classic","automation-science-pack",45}}
local gui_cases={{"mining","classic","iron-ore",60},
  {"chemical-classic","classic","chemical-science-pack",200,2},
  {"items-compact","compact","automation-science-pack",45},
  {"large-classic","classic","chemical-science-pack",220},
  {"partial","classic","automation-science-pack",45}}
if screenshot_profile then
  gui_cases[#gui_cases+1]={"factory-example","classic","electronic-circuit",120}
end
local force,current,index,gui_started,fixture_state
local exercise_stage=1
local function lab(name)
  local s=game.create_surface(name);s.generate_with_lab_tiles=true;return s
end
local function point(e,x,y) return {x=e.position.x+x,y=e.position.y+y} end
local function key(p) return table.concat({p.x,p.y,p.direction,p.type,p.name},":") end
-- Offset markers include directions from the marker to the connector.
local function check_label(panel, port, label)
  local expected=label
  if port.display and port.display.fallback then
    local dx,dy=port.x-port.display.x,port.y-port.display.y
    local parts={}
    if dx~=0 then parts[#parts+1]=math.abs(dx)..(dx>0 and " →" or " ←") end
    if dy~=0 then parts[#parts+1]=math.abs(dy)..(dy>0 and " ↓" or " ↑") end
    expected=expected..(locale=="ru" and "\nДо подключения, кл. (без поворота): "
      or "\nTiles to connection (unrotated): ")..table.concat(parts,", ")
  end
  assert(panel.display_panel_text==expected,"wrong "..label.." label "..key(port))
end
local function contains(list,entity)
  for _,e in pairs(list) do if e==entity then return true end end
  return false
end

local function check_icons(bp,expected)
  local icons=assert(bp.preview_icons,"missing blueprint icons")
  assert(#icons==#expected,helpers.table_to_json(icons))
  for i,icon in ipairs(icons) do
    local signal=icon.signal
    assert(icon.index==i and (signal.type or "item").."/"..signal.name==expected[i],helpers.table_to_json(icons))
  end
  return icons
end

local function inspect(name,bp,expected,icons)
  assert(bp.is_blueprint_setup(),name..": empty blueprint")
  check_icons(bp,icons)
  local original=bp.get_blueprint_entities()
  local text=bp.export_stack();helpers.write_file(name..".txt",text,false)
  bp.clear();assert(bp.import_stack(text)==0,"reimport failed")
  local entries=bp.get_blueprint_entities()
  assert(helpers.table_to_json(original)==helpers.table_to_json(entries),"reimport changed entities")
  local s=lab("placed-"..name)
  local xmin,ymin,xmax,ymax=0,0,0,0
  for _,e in ipairs(entries) do
    local x,y=e.position.x,e.position.y
    xmin=math.min(xmin,x);ymin=math.min(ymin,y);xmax=math.max(xmax,x);ymax=math.max(ymax,y)
  end
  s.request_to_generate_chunks({0,0},math.ceil(math.max(-xmin,-ymin,xmax,ymax)/32)+1)
  s.force_generate_chunk_requests()
  local ghosts=bp.build_blueprint{surface=s,force=force,position={0,0},build_mode=defines.build_mode.forced}
  assert(#ghosts==#entries,("Blueprint placed %d of %d entities."):format(#ghosts,#entries))
  local ports,products,panels,seen,matched={},{},{},{},{}
  local row={name=name,objects=#entries,machines=0,ports={},fallbacks=0,geometry_errors={}}
  row.icons=check_icons(bp,icons)
  for _,g in ipairs(ghosts) do
    local tags=g.tags;local _,e=g.revive();assert(e,"blueprint entity did not revive")
    if e.name=="display-panel" then panels[#panels+1]=e end
    if e.type=="assembling-machine" or e.type=="furnace" then row.machines=row.machines+1 end
    for _,p in ipairs(tags and tags["aether-architect-supplies"] or {}) do
      local id=key(p);assert(not seen[id],"duplicate port "..id);seen[id]=true
      ports[#ports+1]={port=p,entity=e}
    end
    local product=tags and tags["aether-architect-product"]
    if product then products[#products+1]={port=product,entity=e} end
  end
  assert(#ports>0,name..": missing inputs")
  if name~="fixture" then assert(#products>0,name..": missing product outlet") end
  row.product_ports={}
  for _,r in ipairs(products) do
    local p,e=r.port,r.entity
    if p.display then
      local panel=assert(s.find_entity("display-panel",point(e,p.display.x-p.x,p.display.y-p.y)),
        "missing product display "..key(p))
      check_label(panel,p,locale=="ru" and "Выход" or "Output")
      local icon=panel.display_panel_icon
      assert(icon and icon.name==p.name and (icon.type or "item")==p.type,"wrong output icon")
      assert(not matched[panel.unit_number],"shared product display")
      matched[panel.unit_number]=true
    end
    row.product_ports[#row.product_ports+1]=p
  end
  if expected then
    assert(#ports==#expected,"missing or extra port")
    for _,p in ipairs(expected) do assert(seen[key(p)],"lost external port "..key(p)) end
  end
  local offset_x,offset_y
  for _,r in ipairs(ports) do
    local p,e=r.port,r.entity
    local id=key(p);local v=assert(dirs[p.direction]);local x,y=p.display.x-p.x,p.display.y-p.y
    local sx,sy=e.position.x-p.x,e.position.y-p.y
    offset_x,offset_y=offset_x or sx,offset_y or sy
    assert(sx==offset_x and sy==offset_y,"tag on wrong endpoint "..id)
    local panel=assert(s.find_entity("display-panel",point(e,x,y)),"missing matching panel "..id)
    assert(not matched[panel.unit_number],"shared display "..id);matched[panel.unit_number]=true
    check_label(panel,p,locale=="ru" and "Вход" or "Input")
    local icon=panel.display_panel_icon
    assert(icon and icon.name==p.name and (icon.type or "item")==p.type,"wrong icon "..id)
    local distance=x*x+y*y
    local adjacent=distance==1 and x*v[1]+y*v[2]==0
    if not adjacent then row.fallbacks=row.fallbacks+1 end
    row.ports[#row.ports+1]={id=id,port=p,dx=x,dy=y,adjacent=adjacent,entity=e.name}
    r.panel=panel;r.distance=distance;r.adjacent=adjacent;r.delta={x=x,y=y}
  end
  table.sort(row.ports,function(a,b) return a.id<b.id end)
  for _,r in ipairs(products) do
    if r.port.display then
      local p=r.port
      r.delta={x=p.display.x-p.x,y=p.display.y-p.y}
      ports[#ports+1]=r
    end
  end
  -- Remove only labels so physical availability is measured independently of
  -- placement. Other panels' assigned positions still count as unavailable.
  for _,panel in ipairs(panels) do panel.destroy() end
  local function safe(r,x,y)
    local pos=point(r.entity,x,y)
    local direction=dirs[r.port.direction]
    if x*direction[2]==y*direction[1] then return false end
    local touches=0
    local ends={}
    for _,other in ipairs(ports) do
      local dx,dy=pos.x-other.entity.position.x,pos.y-other.entity.position.y
      local v=dirs[other.port.direction]
      if dx*v[2]==dy*v[1] and dx*v[1]+dy*v[2]>=0 then return false end
      local k=other.entity.unit_number
      if math.abs(dx)+math.abs(dy)==1 and not ends[k] then ends[k]=true;touches=touches+1 end
      if other~=r and dx==other.delta.x and dy==other.delta.y then return false end
    end
    return touches==(math.abs(x)+math.abs(y)==1 and 1 or 0)
      and s.can_place_entity{name="display-panel",position=pos,force=force}
  end
  for i,r in ipairs(ports) do
    if i>#row.ports then break end
    local p,e=r.port,r.entity
    local dx,dy=r.delta.x,r.delta.y
    local function geometry(ok,message)
      if not ok then row.geometry_errors[#row.geometry_errors+1]=key(p)..": "..message end
    end
    geometry(safe(r,dx,dy),"unsafe display cell")
    geometry((p.display.fallback==true)==not r.adjacent,"incorrect fallback flag")
    if not r.adjacent then
      local radius=math.ceil(math.sqrt(r.distance))
      local closer=false
      for x=-radius,radius do for y=-radius,radius do
        if x*x+y*y<r.distance and safe(r,x,y) then closer=true end
      end end
      geometry(not closer,"closer safe position exists")
    end
  end
  for _,r in ipairs(ports) do
    local pos=point(r.entity,r.delta.x,r.delta.y)
    assert(s.create_entity{name="display-panel",position=pos,force=force})
  end
  for i=#ports,#row.ports+1,-1 do ports[i]=nil end
  for _,r in ipairs(ports) do
    local p,e=r.port,r.entity;local v=dirs[p.direction]
    if p.type=="item" then
      assert(e.direction==p.direction and (e.type=="transport-belt" or
        (e.type=="underground-belt" and e.belt_to_ground_type=="input")),"not a belt input "..key(p))
    else
      assert(e.type=="pipe" or e.type=="pipe-to-ground","not a pipe input "..key(p))
    end
    r.extension={}
    for n=1,2 do
      local spec={name=p.type=="item" and "transport-belt" or "pipe",
        position=point(e,v[1]*n,v[2]*n),direction=p.direction,force=force}
      assert(s.can_place_entity(spec),"occupied approach "..key(p).." step "..n)
      r.extension[n]=assert(s.create_entity(spec))
    end
    if p.type=="item" then
      assert(contains(e.belt_neighbours.inputs,r.extension[1]) and
        contains(r.extension[1].belt_neighbours.inputs,r.extension[2]),"wrong belt connection "..key(p))
    end
  end
  report.cases[#report.cases+1]=row
  assert(#row.geometry_errors==0,table.concat(row.geometry_errors,"; "))
  return {surface=s,ports=ports,row=row}
end

local function finish(c)
  for _,r in ipairs(c.ports) do
    if r.port.type=="fluid" then
      local id=assert(r.entity.get_fluid_segment_id(1),"no fluid segment")
      for _,e in ipairs(r.extension) do assert(e.get_fluid_segment_id(1)==id,"pipe not connected "..key(r.port)) end
      for _,other in ipairs(c.ports) do
        if other.port.type=="fluid" and other.port.name~=r.port.name then
          assert(other.entity.get_fluid_segment_id(1)~=id,"different fluids share a segment")
        end
      end
    end
  end
  game.delete_surface(c.surface)
  c.row.extensions_verified=true
end

local function prefs(mode)
  return {unit="min",belt=screenshot_profile and "fast-transport-belt" or "transport-belt",
    inserter="fast-inserter",surplus="off",layout_mode=mode,
    external={ ["item/iron-plate"]=true,["item/copper-plate"]=true,["item/steel-plate"]=true,
      ["item/stone-brick"]=true,["item/plastic-bar"]=true,["fluid/water"]=true,["fluid/petroleum-gas"]=true }}
end

local function build(spec)
  local name,mode,target,rate=table.unpack(spec)
  local s=lab("scratch-"..name)
  local inv=game.create_inventory(1);local bp=inv[1];bp.set_stack("blueprint")
  local args={plan_surface=game.surfaces.nauvis,stamp_surface=s,force=force,origin={x=512,y=0},
    keep=false,blueprint=bp,mode=mode,targets={{kind="item",name=target,rate=rate}},
    prefs=prefs(mode)}
  local result,err=P.solve(args);assert(result,err);args.result=result
  local profiler=helpers.create_profiler()
  local b=P.build(args);profiler.stop()
  log({"","AA-GENERATION ",name," ",profiler})
  if name=="fallback" then assert(b.compact.winner=="classic") end
  local icons={"item/"..target}
  if b.compact and b.compact.winner=="compact" then icons[2]="virtual/signal-C" end
  current=inspect(name,bp,b.plan.supply_ports,icons)
  current.row.routing={total=b.routes.total,routed=b.routes.routed,unrouted=#b.routes.unrouted,
    unmerged=b.routes.unmerged,unpiped=b.pipes.unpiped,failed=b.plan.failed,
    winner=b.compact and b.compact.winner}
  assert(s.count_entities_filtered{force=force}==0,"scratch not clean")
  inv.destroy();game.delete_surface(s)
end

local preview
local function build_gui(spec,player)
  local name,mode,target,rate,segments=table.unpack(spec)
  if not gui_started then
    gui_started=game.tick
    local options=prefs(mode)
    if screenshot_profile and name=="factory-example" then
      options.machine_for={["electronic-circuit"]="assembling-machine-2",["copper-cable"]="assembling-machine-2"}
    end
    options.segments=segments
    remote.call("aether-architect-gui-test","create",player,name,target,rate,options,locale)
    if name~="mining" then
      local queued=remote.call("aether-architect","jobs")
      assert(#queued==1 and queued[1].owner=="gui","no factory GUI job")
    end
    if name=="large-classic" then
      local jobs=remote.call("aether-architect","jobs")
      assert(#jobs==1 and jobs[1].phase=="gen" and jobs[1].machines>80,"no staged Classic GUI job")
    end
  end
  if name=="large-classic" and game.tick==gui_started+1 then
    game.take_screenshot{player=player,show_gui=true,force_render=true,path="planner-progress.png"}
  end
  local cursor=player.cursor_stack
  if cursor and cursor.valid_for_read and cursor.is_blueprint then
    local messages
    if name=="partial" then
      messages=remote.call("aether-architect-gui-test","messages")
      assert(messages[1]=="aether-architect.partial-blueprint","partial blueprint was announced as complete")
      for _,key in ipairs(messages) do assert(key~="aether-architect.blueprint-ready","unexpected success message") end
    end
    local icons={"item/"..target}
    if mode=="compact" then icons[2]="virtual/signal-C" end
    check_icons(cursor,icons)
    if name=="items-compact" or name=="chemical-classic" then
      if not preview then
        player.opened=cursor
        preview=game.tick
        return
      elseif game.tick==preview+1 then
        game.take_screenshot{player=player,show_gui=true,force_render=true,path="icons-"..mode..".png"}
        return
      end
      player.opened=nil
      preview=nil
    end
    local inv=game.create_inventory(1);local bp=inv[1];bp.set_stack(cursor);cursor.clear()
    if name=="mining" then
      assert(bp.is_blueprint_setup(),"empty drill blueprint")
      local exported=bp.export_stack()
      helpers.write_file("gui-mining.txt",exported,false)
      bp.clear();assert(bp.import_stack(exported)==0,"drill blueprint reimport failed")
      local drills,belts=0,0
      for _,entry in ipairs(bp.get_blueprint_entities()) do
        local entity_type=prototypes.entity[entry.name].type
        if entity_type=="mining-drill" then drills=drills+1 end
        if entity_type=="transport-belt" then belts=belts+1 end
      end
      assert(drills>0 and belts>0,"drill field is missing drills or belts")
      assert(not player.gui.screen["aether-architect-frame"],"mining GUI did not close after delivery")
      assert(game.surfaces["aether-architect-scratch-"..player.index].count_entities_filtered{force=force}==0,"drill scratch not clean")
      report.cases[#report.cases+1]={name="gui-mining",gui_delivery=true,
        blueprint_export_import=true,icons=check_icons(bp,icons),drills=drills,belts=belts,label=bp.label,description=bp.blueprint_description}
      inv.destroy();gui_started=nil;index=index+1;write()
      return
    end
    if screenshot_profile and name=="factory-example" then
      local view=lab("screenshot-factory-example")
      view.request_to_generate_chunks({0,0},3);view.force_generate_chunk_requests()
      local ghosts=bp.build_blueprint{surface=view,force=force,position={0,0},build_mode=defines.build_mode.forced}
      local left,top,right,bottom=math.huge,math.huge,-math.huge,-math.huge
      local fast_belt,fast_inserter=false,false
      for _,ghost in ipairs(ghosts) do
        local _,entity=ghost.revive();assert(entity,"example blueprint did not revive")
        local box=entity.bounding_box
        left=math.min(left,box.left_top.x);top=math.min(top,box.left_top.y)
        right=math.max(right,box.right_bottom.x);bottom=math.max(bottom,box.right_bottom.y)
        fast_belt=fast_belt or entity.name=="fast-transport-belt"
        fast_inserter=fast_inserter or entity.name=="fast-inserter"
      end
      assert(fast_belt and fast_inserter,"example must use fast belts and inserters")
      local tiles={}
      for x=math.floor(left)-3,math.ceil(right)+3 do
        for y=math.floor(top)-3,math.ceil(bottom)+3 do
          tiles[#tiles+1]={name="concrete",position={x,y}}
        end
      end
      view.set_tiles(tiles,true,false,false)
      local zoom=1.3
      game.take_screenshot{player=player,surface=view,position={(left+right)/2,(top+bottom)/2},
        resolution={math.ceil((right-left+2)*32*zoom),math.ceil((bottom-top+2)*32*zoom)},
        show_gui=false,show_entity_info=true,zoom=zoom,force_render=true,daytime=0,path="factory-example.png"}
    end
    if name=="items-compact" or name=="chemical-classic" then
      -- Frame the actual placed entities. Blueprint coordinates may be far from their anchor.
      local view=lab("screenshot-"..name)
      local center={0,0}
      view.request_to_generate_chunks(center,3);view.force_generate_chunk_requests()
      local ghosts=bp.build_blueprint{surface=view,force=force,position=center,build_mode=defines.build_mode.forced}
      local left,top,right,bottom=math.huge,math.huge,-math.huge,-math.huge
      for _,ghost in ipairs(ghosts) do
        local pos=ghost.position
        left=math.min(left,pos.x);right=math.max(right,pos.x)
        top=math.min(top,pos.y);bottom=math.max(bottom,pos.y)
        local _,entity=ghost.revive();assert(entity,"screenshot blueprint did not revive")
      end
      game.take_screenshot{player=player,surface=view,position={(left+right)/2,(top+bottom)/2},show_gui=false,
        zoom=math.min(1.3,player.display_resolution.width/(32*(right-left+6)),
          player.display_resolution.height/(32*(bottom-top+6))),force_render=true,daytime=0,
        path=name=="items-compact" and "05-blueprint.png" or "07-chemical-classic.png"}
    end
    current=inspect("gui-"..name,bp,nil,icons)
    assert(not player.gui.screen["aether-architect-frame"],"GUI did not close after delivery")
    current.row.gui_delivery=true
    current.row.notification_keys=messages
    current.row.label=bp.label
    current.row.description=bp.blueprint_description
    inv.destroy();gui_started=nil
  elseif #remote.call("aether-architect","jobs")==0 then
    error("Create blueprint did not deliver to the cursor: "..name.."; GUI open: "
      ..tostring(player.gui.screen["aether-architect-frame"]~=nil).."; cursor: "
      ..(cursor and cursor.valid_for_read and cursor.name or "empty"))
  end
end

local function fixture()
  if fixture_state then
    local s,plan=table.unpack(fixture_state)
    assert(s.is_chunk_generated({10,10}) and not s.is_chunk_generated({9,10}),
      "fixture needs ungenerated chunk: "..tostring(s.is_chunk_generated({10,10})).."/"..tostring(s.is_chunk_generated({9,10})))
    local inv=game.create_inventory(1);local bp=inv[1];bp.set_stack("blueprint")
    local w,_,err=Supply.blueprint(bp,s,force,{left_top={x=320,y=320},right_bottom={x=352,y=352}},plan,false)
    assert(w,err)
    local targets={{kind="fluid",name="molten-iron"},{name="calcite"},{kind="fluid",name="molten-iron"},
      {name="iron-plate"},{name="copper-plate"},{name="coal"}}
    Supply.set_icons(bp,targets,true)
    check_icons(bp,{"fluid/molten-iron","item/calcite","item/iron-plate","virtual/signal-C"})
    Supply.set_icons(bp,targets,false)
    current=inspect("fixture",bp,plan.supply_ports,{"fluid/molten-iron","item/calcite","item/iron-plate","item/copper-plate"})
    assert(current.row.fallbacks==1,"fixture must have exactly one fallback")
    assert(bp.blueprint_description:find("Shifted markers (",1,true) and
      bp.blueprint_description:find("Tiles from the marker to the connection",1,true),"no fallback disclosure")
    inv.destroy();game.delete_surface(s)
    return
  end
  local s=lab("scratch-fixture")
  s.request_to_generate_chunks({336,336},1);s.force_generate_chunk_requests()
  local plan={blocked={},placed=0,supply_ports={}}
  local function put(name,x,y,direction)
    assert(s.create_entity{name=name,position={x+320.5,y+320.5},force=force,direction=direction})
  end
  local function port(kind,name,x,y,d)
    put(kind=="item" and "transport-belt" or "pipe",x,y,d)
    plan.supply_ports[#plan.supply_ports+1]={x=x+320,y=y+320,direction=d,type=kind,name=name}
  end
  port("item","iron-plate",4,4,4);port("item","iron-plate",4,5,4)
  port("item","iron-plate",4,6,4) -- the middle end needs a fallback
  port("fluid","water",0,14,12);put("stone-wall",0,13)
  port("fluid","petroleum-gas",18,12,0)
  port("item","copper-plate",22,15,8)
  -- One otherwise free side cell abuts BOTH ends and must not label either.
  port("item","copper-plate",8,23,4);port("item","iron-plate",8,25,4)
  -- At the chunk boundary force the only direct candidate into an ungenerated chunk.
  port("item","copper-plate",0,2,8);put("stone-wall",1,2)
  if s.is_chunk_generated({9,10}) then s.delete_chunk({9,10}) end
  fixture_state={s,plan}
end

script.on_event(defines.events.on_tick,function()
  if report.status~="running" then return end
  local ok,err=xpcall(function()
    local player=graphical and game.connected_players[1]
    if graphical and (not player or game.tick<60) then return end
    if not force then
      if not graphical then
        local chain={
          {recipe="electronic-circuit",machine="assembling-machine-2",count=4,crafts_per_sec=4},
          {recipe="copper-cable",machine="assembling-machine-2",count=4,crafts_per_sec=6},
        }
        local ctx={belt_ips=15}
        assert(Layout.plan_margin(chain,ctx)==Layout.consts(ctx).MARGIN_X,
          "12 cables/s need one trunk even with both a producer and a consumer")
        chain[2].crafts_per_sec=12
        assert(Layout.plan_margin(chain,ctx)==Layout.consts(ctx).MARGIN_X+2,
          "24 cables/s need a second trunk even when demand is lower")
        chain[1].crafts_per_sec=12;chain[2].crafts_per_sec=18
        assert(Layout.plan_margin(chain,ctx)==Layout.consts(ctx).MARGIN_X+8,
          "parallel trunks retain the full margin for branches and merges")
      end
      if locale then
        assert(player.locale==locale,"expected locale "..locale..", got "..player.locale)
        report.locale=player.locale
        report.display={width=player.display_resolution.width,height=player.display_resolution.height,
          scale=player.display_scale}
        assert(math.abs(player.display_scale-expected_ui_scale)<0.01,
          "unexpected UI scale: "..player.display_scale)
      end
      if player and player.controller_type==defines.controllers.cutscene then player.exit_cutscene() end
      if player and player.gui.screen.sandbox_window then player.gui.screen.sandbox_window.destroy() end
      if player then player.game_view_settings.show_minimap=false end
      force=player and player.force or game.create_force("supply-regression")
      force.research_all_technologies();index=1;write()
    end
    if graphical and exercise_stage<=6 then
      if remote.call("aether-architect-gui-test","exercise",player,exercise_stage) then
        exercise_stage=exercise_stage+1
      end
    elseif current then finish(current);current=nil;index=index+1;write()
    elseif graphical then
      if gui_cases[index] then build_gui(gui_cases[index],player)
      else
        report.translations=remote.call("aether-architect-gui-test","translations")
        for _,translation in ipairs(report.translations) do
          assert(translation.translated, "missing translation: "..translation.result)
        end
        report.status="passed";write()
      end
    elseif cases[index] then build(cases[index])
    elseif index==#cases+1 then fixture()
    else report.status="passed";write() end
  end,debug.traceback)
  if not ok then report.status="error";report.error=err;write() end
end)
