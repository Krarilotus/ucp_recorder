local native = require('code/native')
local allSites = require('code/engine-sites')
local M = {}
-- Lua 5.4 decodes directly in C; the LuaJIT-compatible path retains the same
-- signed little-endian representation without building intermediate tables.
local unpackResource=string.unpack or function(_,data,offset)
  local a,b,c,d=data:byte(offset,offset+3)
  local value=a+b*256+c*65536+d*16777216
  return value>=2147483648 and value-4294967296 or value
end

-- Map Extensions 1.2+ reports the save functions it resolved and wrapped. When it
-- names exactly the functions of this verified profile, its own wrapper replaces
-- Recorder's byte check there (its hook form may change). Anything else (no API,
-- an error, another interface version, other addresses) keeps the checked static
-- sites below, as with Map Extensions 1.0.0.
local function ownerSites(sites)
  local owner=modules and modules['map-extensions']
  if not (owner and type(owner.getNativeSaveInterface)=='function') then return nil end
  local ok,interface=pcall(owner.getNativeSaveInterface,owner)
  local matches=ok and type(interface)=='table' and interface.version==1 and interface.sectionCount==122
    and interface.descriptorSize==16 and interface.readWorld==sites.readWorld.address
    and interface.writeWorld==sites.save.address and interface.packager==sites.packager
    and interface.sections==sites.sections
  if not matches then
    log(INFO,'Map Extensions save interface not used: '..
      (ok and 'it does not match this game profile' or tostring(interface)))
    return nil
  end
  local bound={}
  for key,value in pairs(sites) do bound[key]=value end
  bound.save={address=sites.save.address,bytes={}}
  bound.readWorld={address=sites.readWorld.address,bytes={}}
  return bound
end

-- UCP2-Legacy 2.15.3 o_keys writes JMP rel32 and four NOPs at the map-name
-- entry. Its trampoline returns its Quicksave name while its flag is set and
-- otherwise runs the displaced entry and resumes at entry+9. Recorder's replay
-- override chains to that trampoline; any other patch keeps the byte guard.
local function rel32(bytes,i)
  local value=bytes[i]+bytes[i+1]*256+bytes[i+2]*65536+bytes[i+3]*16777216
  return value>=2147483648 and value-4294967296 or value
end
local function legacyMapName(sites)
  local site=sites.mapName
  local entry=core.readBytes(site.address,9)
  if entry[1]~=0xE9 or entry[6]~=0x90 or entry[7]~=0x90 or entry[8]~=0x90 or entry[9]~=0x90 then
    return sites
  end
  local trampoline=(site.address+5+rel32(entry,2))%4294967296
  local body=core.readBytes(trampoline,31)
  local shape={0x80,0x3D,false,false,false,false,0x00,0x74,0x08,0xB8,false,false,false,false,0xC2,0x04,0x00}
  for _,b in ipairs(site.bytes) do shape[#shape+1]=b end
  shape[#shape+1]=0xE9
  for i,b in ipairs(shape) do if b and body[i]~=b then return sites end end
  if (trampoline+31+rel32(body,28))%4294967296~=site.address+#site.bytes then return sites end
  log(INFO,'Recorder chains the map-name entry to UCP2-Legacy quickload')
  local bound={}
  for key,value in pairs(sites) do bound[key]=value end
  bound.mapName={address=site.address,bytes=site.bytes,chain=trampoline}
  return bound
end

function M.verify()
  local sites = assert(allSites[native.profile.name])
  local adapter=require('code/automarket-replay')
  sites=legacyMapName(ownerSites(sites) or sites)
  if adapter.version('protocol') then
    assert(core.readByte(sites.execute.address+8)==0xE9,
      'Protocol dispatch hook is unavailable after initialization')
  end
  for name, site in pairs(sites) do
    if type(site)=='table' and #site.bytes>0 and not site.chain then
      local actual=core.readBytes(site.address, #site.bytes)
      -- map-extensions wraps this callable entry to include extension save data.
      -- We call that entry, never bypass or overwrite its five-byte hook.
      -- RPS hookCode uses CALL rel32 in the shipped framework; other supported
      -- wrappers use JMP rel32. Keep the untouched sixth byte checked below.
      local wrappedSave=(name=='save' or name=='readWorld') and adapter.saveHookAvailable()
        and (actual[1]==0xE8 or actual[1]==0xE9)
      require('code/hook-check').verify(site,'Recorder session hook conflicts at '..name,
        actual,wrappedSave and 5 or 0)
    end
  end
  return sites
end

function M.new(sites)
  local e={sites=sites, base=native.addr(0x191d768), rng=native.addr(0x1a279c0)}
  e.schedule=core.exposeCode(native.addr(0x480210),5,1)
  e.saveNative=core.exposeCode(sites.save.address,2,1)
  e.loadNative=core.exposeCode(sites.load.address,1,0)
  e.readWorldNative=core.exposeCode(sites.readWorld.address,2,1)
  e.haltingMenuNative=core.exposeCode(sites.haltingMenu.address,1,1)
  e.buffer=core.allocate(1260,true)
  e.pathBuffer=core.allocate(512,true)
  e.pathOverride=core.allocate(4,true)
  e.scope=core.allocate(4,true)
  e.offlineFlag=core.allocate(4,true)
  M.resetCommands(e)
  return setmetatable(e,{__index=M})
end

function M:resetCommands()
  if self.trace then self.trace:observe('stop','game/session transition') end
  self.journal=require('code/command-journal').new()
  self.received={}
  self.executing=nil
end

function M:tick() return core.readInteger(native.addr(0x1fe7da8)) end
function M:calendarMonth()
  local address=self.sites.calendar.value
  return require('code/snapshot-cadence').month(core.readInteger(address+4),core.readInteger(address))
end
function M:player() return core.readInteger(native.addr(0x1a275dc)) end
function M:singlePlayer()
  local mode=core.readInteger(self.base+0x618)
  return mode==0 or mode==99
end
function M:localSession() return self.offline~=nil or self:singlePlayer() end
function M:loadedSkirmish()
  -- The load handler requests the game view before returning. currentView (+0xc)
  -- remains the load dialog until the menu loop commits requestedView (+0x18).
  return self:singlePlayer() and core.readInteger(self.sites.gameCore+0x18)==14
    and core.readInteger(self.sites.gameCore+0x68)==3
end
function M:setScope(active)
  assert(not active or self:localSession(),'Replay simulation scope requires a local session')
  core.writeInteger(self.scope,active and 1 or 0)
end
function M:pause()
  if self:localSession() then self:setPaused(true) end
end
function M:setPaused(value)
  assert(type(value)=='boolean' and self:localSession(),'Pause control requires a local session')
  core.writeInteger(self.sites.paused,value and 1 or 0)
end
function M:isLogicallyPaused() return core.readInteger(self.sites.paused)~=0 end
function M:isPaused()
  return self:isLogicallyPaused() or self.haltingMenuNative(self.sites.gameCore)~=0
end
function M:presentationSpeed() return core.readInteger(self.sites.gameCore+0xc8) end
function M:withReplaySpeedInput(action)
  assert(self:localSession(),'Replay speed control requires a local session')
  -- Native +/- admits SP (0) and spectator (99), not a recorded MP mode.
  -- Scope only the synchronous speed-key dispatch; restore the recorded mode
  -- before returning to any simulation/transport work, including on failure.
  local address=self.base+0x618
  local mode=core.readInteger(address)
  local changed=mode~=0 and mode~=99
  if changed then core.writeInteger(address,99) end
  local ok,result=xpcall(action,debug.traceback)
  if changed then core.writeInteger(address,mode) end
  assert(ok,result)
  return result
end

function M:rngState()
  return {core.readSmallInteger(self.rng),core.readSmallInteger(self.rng+2),
    core.readInteger(self.rng+0x9c48),core.readInteger(self.rng+0x9c4c)}
end

function M:rngData()
  local data=core.readString(self.rng,0x9c50)
  assert(type(data)=='string' and #data==0x9c50,'Incomplete native RNG state')
  return data
end

function M:newRecordingBoundary()
  return require('code/recording-boundary').new(self)
end

function M:resourceData()
  local blocks={}
  for player=1,8 do
    -- Read each native block once without allocating an intermediate byte table.
    local data=core.readString(self.sites.playerResources+player*0x39f4,100)
    assert(type(data)=='string' and #data==100,'Incomplete native resource state')
    blocks[player]=data
  end
  return table.concat(blocks)
end

function M:resourceState(data)
  data=data or self:resourceData()
  assert(type(data)=='string' and #data==800,'Incomplete native resource state')
  local values={}
  for offset=1,800,4 do values[#values+1]=unpackResource('<i4',data,offset) end
  return values
end

function M:networkState()
  local state={mode=core.readInteger(self.base+0x618),localPlayer=self:player(),
    syncStatus=core.readInteger(self.base+0xb98),handles={},roster={}}
  for slot=1,8 do
    local handle=core.readInteger(self.base+0x6a8+slot*4)
    local ai=core.readInteger(self.base+0x714+slot*4)
    state.handles[slot]=handle
    state.roster[slot]={slot=slot,kind=handle~=-1 and 'human' or (ai~=0 and 'ai' or 'empty'),
      ai=ai,variation=core.readInteger(self.base+0x738+slot*4)}
  end
  return state
end

M.saveSnapshot=require('code/native-snapshots').saveSnapshot
M.loadSnapshot=require('code/native-snapshots').loadSnapshot

function M:canSchedule()
  local index=core.readInteger(self.base+self.sites.writeIndexOffset)
  if index<0 or index>=200 then return false end
  if self.journal.slots[index] then return false end
  local state=core.readByte(self.base+0x3c67c+index*1272+9)
  return state==0 or state==10
end

function M:validateQueued(slot,command)
  local address=self.base+0x3c67c+slot*1272
  assert(core.readByte(address+9)==1,'Replay ring entry is not pending')
  assert(core.readInteger(address)==command.time,'Native command scheduling tick changed')
  assert(core.readInteger(address+4)==command.player,'Native replay sender changed')
  assert(core.readByte(address+8)==command.commandCategory,'Native replay category changed')
  assert(require('code/utils').tableToHex(core.readBytes(address+10,command.size)):upper()==command.data:upper(),
    'Native replay payload changed')
end

function M:scheduleCommand(command)
  require('code/validation').command(command)
  assert(self:localSession(),'Replay enqueue requires a local session')
  assert(self.expectedSize==nil,'Nested replay enqueue is unsupported')
  assert(self:canSchedule(),'Native command ring is full')
  local bytes=require('code/utils').hexToTable(command.data)
  for i=#bytes+1,1260 do bytes[i]=0 end
  core.writeBytes(self.buffer,bytes)
  local slot=core.readInteger(self.base+self.sites.writeIndexOffset)
  local address=self.base+0x3c67c+slot*1272
  local oldSlot=core.readBytes(address,1272)
  local scratch={}
  for _,offset in ipairs({self.sites.writeIndexOffset,0x2d824,0x2d828,0x2d830,self.sites.writeIndexOffset+4}) do
    scratch[offset]=core.readInteger(self.base+offset)
  end
  self.expectedSize=command.size
  self.copyError=nil; self.copySeen=false
  -- protocol 1.0.0's receive callback reads this native packet buffer even when
  -- the scheduler was given a different pointer. Restore it after the copy.
  local received=self.base+0xcdc
  local oldReceived
  if command.commandCategory==122 then
    oldReceived=core.readBytes(received,1260)
  end
  local ok,reason=xpcall(function()
    if oldReceived then core.writeBytes(received,bytes) end
    self.schedule(self.base,command.commandCategory,command.player,command.time,self.buffer)
    assert(not self.copyError,self.copyError)
    assert(self.copySeen,'Native scheduler did not copy the replay payload')
    assert(core.readInteger(self.base+self.sites.writeIndexOffset)==(slot+1)%200,
      'Native scheduler did not advance exactly one ring slot')
    self:validateQueued(slot,command)
  end,debug.traceback)
  if oldReceived then core.writeBytes(received,oldReceived) end
  self.expectedSize=nil; self.copySeen=nil
  if not ok then
    -- Roll back queue storage/scratch only, not arbitrary effects of a native
    -- handler. The session guard halts playback on any failed enqueue.
    core.writeBytes(address,oldSlot)
    for offset,value in pairs(scratch) do core.writeInteger(self.base+offset,value) end
    error(reason)
  end
  self.journal:queue(slot,command)
end

function M:selectPlayback(recorder)
  assert(self:localSession() and recorder.status=='playing','Replay dispatch is not active')
  -- Viewer pause belongs to playback, independently of whether the original
  -- recording accepted commands while paused. Do not consume its stream yet.
  if self:isPaused() then return 0 end
  recorder:feed()
  local entries=self.journal:select(self:tick())
  -- Reject unknown pending entries before *any* handler in this batch runs.
  for slot=0,199 do
    local state=core.readByte(self.base+0x3c67c+slot*1272+9)
    if state~=0 and state~=10 then
      local source=assert(self.journal.slots[slot],'Untracked native command in replay ring')
      self:validateQueued(slot,source.command)
    end
  end
  for _,item in ipairs(entries) do
    require('code/validation').sessionCommand(item.entry.command,recorder.manifest)
    self:validateQueued(item.slot,item.entry.command)
  end
  for i=0,99 do
    local item=entries[i+1]
    core.writeInteger(self.base+self.sites.selectedOffset+i*8,item and item.slot or 0)
    core.writeInteger(self.base+self.sites.selectedOffset+i*8+4,item and item.entry.command.player or 0)
  end
  core.writeInteger(self.base+self.sites.selectedCountOffset,#entries)
  return #entries>0 and 1 or 0
end

function M:commandsPending()
  return self.journal:pending()
end

function M:abortPlayback()
  if not self:localSession() then return end
  core.writeInteger(self.base+self.sites.selectedCountOffset,0)
  for slot in pairs(self.journal.slots) do
    core.writeByte(self.base+0x3c67c+slot*1272+9,10)
  end
end

function M:beforeCommand(recorder)
  assert(not self.executing,'Nested native command execution is unsupported')
  local slot=require('code/validation').integer(core.readInteger(self.base+0x2d824),0,199,'native ring slot')
  local address=self.base+0x3c67c+slot*1272
  local source=recorder.mode=='play' and self.journal.slots[slot] or self.received[slot]
  assert(source,'Native command has no captured payload/ownership')
  local command=source.command
  local actual={commandCategory=core.readByte(address+8),time=self:tick(),player=core.readInteger(self.base+self.sites.actorOffset),
    size=command.size,data=require('code/utils').tableToHex(core.readBytes(address+10,command.size))}
  if recorder.mode=='play' and recorder.manifest.multiplayer then
    actual.beforeRng=command.beforeRng; actual.afterRng=command.afterRng
    require('code/tick-journal').input(self,command.beforeRng)
  end
  require('code/validation').sessionCommand(actual,recorder.manifest)
  assert(core.readInteger(address)==command.time,'Native command scheduling tick changed')
  assert(actual.commandCategory==command.commandCategory and actual.data:upper()==command.data:upper(),
    'Native command changed between receipt and execution')
  if recorder.mode=='play' then self.journal:before(slot,actual) end
  self.executing={slot=slot,source=source,command=actual}
end

function M:captureCommand(size, payload)
  local validation=require('code/validation')
  validation.integer(size,0,1260,'native payload size')
  local slot=validation.integer(core.readInteger(self.base+0x2d824),0,199,'native ring slot')
  local address=self.base+0x3c67c+slot*1272
  self.received[slot]={command={commandCategory=core.readByte(address+8),time=core.readInteger(address),
    size=size,data=require('code/utils').tableToHex(core.readBytes(payload or address+10,size))}}
end

function M:afterCommand(recorder)
  local current=self.executing
  self.executing=nil
  if not current then return end
  if recorder.mode=='play' then
    if recorder.manifest.multiplayer then
      require('code/tick-journal').check(self,current.source.command.afterRng,'after command')
    end
    self.journal:after(current.slot,current.source)
  else
    self.received[current.slot]=nil
    recorder:onExecutedCommand(current.command)
  end
end

function M:install(recorder)
  local originalQueue
  -- Extra recorded work precedes command-context initialization. Running it
  -- beside the handler would let world updates overwrite its actor/parameters.
  core.detourCode(function(registers)
    if self:localSession() and not self.loading and recorder.active then
      recorder:guard(function() recorder:beforeCommandWork() end)
    end
    return registers
  end,self.sites.commandBoundary.address,#self.sites.commandBoundary.bytes)
  local resources=require('code/resource-hooks')
  resources.install(self.sites.fileName,self.pathOverride,self.pathBuffer,true)
  local dummy=core.allocate(16,true); core.writeString(dummy,'replay\0')
  resources.install(self.sites.mapName,self.pathOverride,dummy,false)
  originalQueue=core.hookCode(function(this,category)
    if self.offlineLoading then return 0 end
    if recorder.mode=='play' and self:localSession() and not self.loading then return 0 end
    return originalQueue(this,category)
  end,self.sites.queue.address,2,1,#self.sites.queue.bytes)
  local originalSelect
  originalSelect=core.hookCode(function(this)
    if recorder.mode~='play' or not self:localSession() or self.loading then return originalSelect(this) end
    core.writeInteger(self.base+self.sites.selectedCountOffset,0)
    if recorder.status~='playing' then return 0 end
    local result=0
    local ok=recorder:guard(function()
      assert(this==self.base,'Unexpected replay command receiver')
      result=self:selectPlayback(recorder)
    end)
    return ok and result or 0
  end,self.sites.select.address,1,1,#self.sites.select.bytes)
  -- Local input handlers build payloads directly in the ring. They never pass
  -- through the received-packet copy below, in SP as well as MP. Observe after
  -- that handler returns, before transmission advances the write cursor.
  -- Share this hook with optional MP diagnostics instead of detouring it twice.
  core.detourCode(function(registers)
    if self.trace then self.trace:observe('locallyQueuedCommand') end
    if recorder.active and recorder.status=='recording' and self:singlePlayer() then
      recorder:guard(function()
        self:captureCommand(core.readInteger(self.base+0x2d830))
      end)
    end
    return registers
  end,self.sites.localTimed.address,#self.sites.localTimed.bytes)
  -- Replace exactly MOV EAX,[ESI+commandSize] before the timed payload copy.
  -- A corrupt record cannot cause a native read beyond its declared payload.
  core.writeCode(self.sites.copySize.address,{0x90,0x90,0x90,0x90,0x90,0x90})
  core.detourCode(function(registers)
    local size=core.readInteger(registers.ESI+0x2d830)
    if self.expectedSize then
      self.copySeen=true
      if registers.EDX~=self.buffer or size~=self.expectedSize then
        self.copyError='Native payload size or source differs from replay record'
        size=0
      end
    end
    registers.EAX=size
    if self.trace then self.trace:observe('receivedCommand',registers.EDX,size) end
    if recorder.active and recorder.status=='recording' and self:singlePlayer() then
      local ok=recorder:guard(function()
        self:captureCommand(size,registers.EDX)
      end)
      if not ok then registers.EAX=0 end -- do not copy an invalid native length after stopping
    end
    return registers
  end,self.sites.copySize.address,6)
  -- This instruction precedes protocol's dispatch hook. Leave its hook intact.
  -- Failed playback must not dispatch file-controlled commands. A recording
  -- failure detaches capture; the live player's native command still executes.
  core.writeCode(self.sites.execute.address,{0x90,0x90,0x90,0x90,0x90,0x90,0x90,0x90})
  core.detourCode(function(registers)
    local category=core.readByte(registers.ESI+registers.ECX+0x3c684)
    registers.EDX=category<128 and category or category-256 -- original MOVSX
    if self.trace then self.trace:observe('beforeCommand') end
    if self:localSession() and not self.loading and recorder.active then
      local ok=recorder:guard(function()
        assert(recorder.status=='playing' or recorder.status=='recording','Replay session is stopped')
        self:beforeCommand(recorder)
      end)
      if not ok and recorder.mode=='play' then registers.EDX=0 end
    end
    return registers
  end,self.sites.execute.address,8)
  core.detourCode(function(registers)
    if self.trace then self.trace:observe('afterCommand') end
    if self:localSession() and not self.loading and recorder.active then
      recorder:guard(function() self:afterCommand(recorder) end)
    end
    return registers
  end,self.sites.executed.address,6)
end

return M
