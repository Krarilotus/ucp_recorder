-- Simulation fields the native save omits: the entity slot cursor, and the
-- separate-area totals that belong to the saved area layer (sections 1021/1023).
-- Restore points keep them; playback writes them back after the native load.
local validation=require('code/validation')
local M={AREAS=1000}
local bound

-- processGameTick passes each state object in ECX to these callees. Both
-- patterns are unique in Crusader and Extreme 1.41; the callee bytes prove the
-- field offsets.
local sites={
  -- updateEntities: everyTenTicks (+0x08) = 25 on every tenth tick.
  {name='entity slot cursor',object=1,call=6,check=0x22,
    pattern='B9 ? ? ? ? E8 ? ? ? ? B9 ? ? ? ? E8 ? ? ? ? 8B CE E8 ? ? ? ? 8B CE E8 ? ? ? ? B9 ? ? ? ? E8 ? ? ? ? B9 ? ? ? ? E8 ? ? ? ? B9',
    bytes={0x2B,0xC8,0x75,0x07,0xC7,0x46,0x08,0x19,0,0,0}},
  -- updateSeparateAreaTileMap clears pending (+0x6C), totalZones (+0xCC) and
  -- sum (+0x1080), then addresses zoneSizesArray (+0xE0).
  {name='separate area totals',object=3,call=8,check=0x63,
    pattern='6A 00 B9 ? ? ? ? E8 ? ? ? ? B9 ? ? ? ? E8 ? ? ? ? B9 ? ? ? ? E8 ? ? ? ? B9 ? ? ? ? E8 ? ? ? ? B9 ? ? ? ? E8 ? ? ? ? 6A 00 B9',
    bytes={0x89,0x4E,0x6C,0x89,0x8E,0xCC,0,0,0,0x89,0x8E,0x80,0x10,0,0,0x89,0x4D,0xFC,0x8D,0xBE,0xE0,0,0,0}},
}

function M.bind()
  local objects={}
  for i,site in ipairs(sites) do
    local ok,reason=pcall(function()
      local address=assert(core.AOBScan(site.pattern),'native site not found')
      local call=address+site.call
      local callee=(call+4+core.readInteger(call))%4294967296
      require('code/hook-check').verify({address=callee+site.check,bytes=site.bytes},'native layout differs')
      objects[i]=core.readInteger(address+site.object)
    end)
    if not ok then
      log(ERROR,'Recorder restore points omit the '..site.name..': '..tostring(reason))
      return
    end
  end
  local area=objects[2]
  bound={cursor=objects[1]+0x08,pending=area+0x6c,count=area+0xcc,sizes=area+0xe0,total=area+0x1080}
end

function M.read()
  if not bound then return nil end
  local sizes,last={},0
  for i=1,M.AREAS do
    sizes[i]=core.readInteger(bound.sizes+(i-1)*4)
    if sizes[i]~=0 then last=i end
  end
  for i=M.AREAS,last+1,-1 do sizes[i]=nil end
  return {entitySlot=core.readInteger(bound.cursor),areaPending=core.readInteger(bound.pending),
    areaCount=core.readInteger(bound.count),areaSizes=sizes,areaTotal=core.readInteger(bound.total)}
end

function M.validate(state)
  assert(type(state)=='table' and type(state.areaSizes)=='table' and #state.areaSizes<=M.AREAS,
    'Invalid unsaved simulation state')
  for _,key in ipairs({'entitySlot','areaPending','areaCount','areaTotal'}) do
    validation.integer(state[key],-2147483648,2147483647,key)
  end
  for _,size in ipairs(state.areaSizes) do validation.integer(size,-2147483648,2147483647,'area size') end
  return state
end

-- Points and recordings without these values load as before.
function M.restore(state)
  if state==nil or not bound then return end
  M.validate(state)
  core.writeInteger(bound.cursor,state.entitySlot)
  core.writeInteger(bound.pending,state.areaPending)
  core.writeInteger(bound.count,state.areaCount)
  for i=1,M.AREAS do core.writeInteger(bound.sizes+(i-1)*4,state.areaSizes[i] or 0) end
  core.writeInteger(bound.total,state.areaTotal)
end

return M
