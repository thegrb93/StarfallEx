-- Global to all starfalls
local net = net
local checkluatype = SF.CheckLuaType
local IsValid = FindMetaTable("Entity").IsValid

local StreamManager = {
	__index = {
		canWriteStream = function(self)
			self:cleanupWriteStreams()
			local active = table.Count(self.writeStreams)+table.Count(self.placeholders)
			return active<16, active
		end,
		addWriteStream = function(self, instance, str, nocompress)
			local placeholder = {placeholder = true}
			self.placeholders[placeholder] = {instance}

			return function()
				if self.placeholders[placeholder] then
					local recipients = SERVER and (instance.data.net.netRecipients[1] and instance.data.net.netRecipients or player.GetHumans()) or nil
					local stream = net.WriteStream(str, function() end, nocompress, recipients)
					if stream then
						self.writeStreams[stream] = self.placeholders[placeholder]
					end
					self.placeholders[placeholder] = nil
				else
					net.WriteUInt(0, 32)
				end
			end
		end,
		cleanupWriteStreams = function(self)
			for stream in pairs(self.writeStreams) do
				if net.Stream.WriteStreams.queue[stream.identifier] ~= stream then
					self.writeStreams[stream] = nil
				end
			end
		end,
		cleanupPlaceholders = function(self, instance)
			for stream, data in pairs(self.placeholders) do
				if data[1]==instance then
					self.writeStreams[stream] = nil
				end
			end
		end,
		isWriting = function(self)
			self:cleanupWriteStreams()
			return not (table.IsEmpty(self.writeStreams) and table.IsEmpty(self.placeholders))
		end,
		canReadStream = function(self)
			return self.readStream==false
		end,
		addReadStream = function(self, instance, stream)
			self.readStream = {instance, stream}
		end,
		cancelReadStream = function(self)
			self.readStream[2]:Remove()
			self.readStream = false
		end,
		isReading = function(self)
			return self.readStream~=false
		end,
		deinitialize = function(self, instance)
			if self.readStream and self.readStream[1] == instance then
				self.readStream[2]:Remove()
				self.readStream = false
			end
			for stream, v in pairs(self.writeStreams) do
				if v[1] == instance then
					stream:Remove()
					self.writeStreams[stream] = nil
				end
			end
			for stream, v in pairs(self.placeholders) do
				if v[1] == instance then
					self.placeholders[stream] = nil
				end
			end
		end,
	},
	__call = function(t, ply)
		return setmetatable({
			ply = ply,
			placeholders = {},
			writeStreams = {},
			readStream = false
		}, t)
	end,
	plyStreams = SF.EntityTable("playerStreams")
}
setmetatable(StreamManager, StreamManager)
getmetatable(StreamManager.plyStreams).__index = function(t, k) local r=StreamManager(k) t[k] = r return r end
SF.StreamManager = StreamManager

local netBurst = SF.BurstObject("net", "net message", 5, 10, "Regen rate of net message burst in kB/sec.", "The net message burst limit in kB.", 1000 * 8)
SF.NetBurst = netBurst
local netMax = 64000

if SERVER then
	util.AddNetworkString("SF_netmessage")
end

net.Receive("SF_netmessage", function(len, ply)
	local ent = net.ReadEntity()
	if IsValid(ent) then
		local instance = ent.instance
		if instance and instance.runScriptHook then
			local name = net.ReadString()
			len = len - MAX_EDICT_BITS - (#name + 1) * 8 -- This gets rid of the 2-byte entity, and the null-terminated string, making this now quantify the length of the user's net message

			instance.data.net.ply = ply
			local recv = instance.data.net.receives[name]
			if recv then
				instance:runFunction(recv, len, instance.Types.Player.Wrap(ply))
			else
				instance:runScriptHook("net", name, len, instance.Types.Player.Wrap(ply))
			end
			instance.data.net.ply = nil

		end
	end
end)


--- Net message library. Used for sending data from the server to the client and back
-- @name net
-- @class library
-- @libtbl net_library
SF.RegisterLibrary("net")


return function(instance)

local net_library = instance.Libraries.net
local ents_methods, ent_meta, ewrap, eunwrap = instance.Types.Entity.Methods, instance.Types.Entity, instance.Types.Entity.Wrap, instance.Types.Entity.Unwrap
local ang_meta, awrap, aunwrap = instance.Types.Angle, instance.Types.Angle.Wrap, instance.Types.Angle.Unwrap
local vec_meta, vwrap, vunwrap = instance.Types.Vector, instance.Types.Vector.Wrap, instance.Types.Vector.Unwrap
local col_meta, cwrap, cunwrap = instance.Types.Color, instance.Types.Color.Wrap, instance.Types.Color.Unwrap
local mtx_meta, mwrap, munwrap = instance.Types.VMatrix, instance.Types.VMatrix.Wrap, instance.Types.VMatrix.Unwrap

local vunwrap1
local netStarted = false
local netSize = 0
local netData
local netReceives = {}
local netRecipients = {}
local plyStreams = StreamManager.plyStreams[instance.player]
instance.data.net = {receives = netReceives, netRecipients = netRecipients}
instance:AddHook("initialize", function()
	vunwrap1 = vec_meta.QuickUnwrap1
end)
instance:AddHook("deinitialize", function()
	plyStreams:deinitialize(instance)
end)

local write = {
	string = function(v)
		if #v>netMax then SF.Throw("String is too large! (Should be less than "..netMax.."): "..#v, 3) end
		netSize = netSize + (#v+1)*8
		netData[#netData + 1] = {net.WriteString, v}
	end,
	data = function(v, size)
		if size>#v then SF.Throw("Invalid length "..size.." for input string of size "..(#v), 3) end
		if size>netMax then SF.Throw("Data is too large! (Should be less than "..netMax.."): "..size, 3) end
		netSize = netSize + size*8
		netData[#netData + 1] = {net.WriteData, v, size}
	end,
	int = function(v, size)
		netSize = netSize + size
		netData[#netData + 1] = {net.WriteInt, v, size}
	end,
	uint = function(v, size)
		netSize = netSize + size
		netData[#netData + 1] = {net.WriteUInt, v, size}
	end,
	uint64 = function(v)
		netSize = netSize + 64
		netData[#netData + 1] = {net.WriteUInt64, v}
	end,
	float = function(v)
		netSize = netSize + 32
		netData[#netData + 1] = {net.WriteFloat, v}
	end,
	double = function(v)
		netSize = netSize + 64
		netData[#netData + 1] = {net.WriteDouble, v}
	end,
	bool = function(v)
		netSize = netSize + 1
		netData[#netData + 1] = {net.WriteBool, v}
	end,
	stream = function(v)
		netSize = netSize + 64
		netData[#netData + 1] = {v}
	end,
}

local function net_reset()
	netSize = 0
	netData = {}
	netStarted = false
	plyStreams:cleanupPlaceholders(instance)
end

local function net_write(unreliable)
	net.Start("SF_netmessage", unreliable)
	net.WriteEntity(instance.entity)
	for _, v in ipairs(netData) do
		v[1](unpack(v, 2))
	end
	net_reset()
end

--- Starts the net message
-- @shared
-- @param string name The message name
function net_library.start(name)
	if netStarted then SF.Throw("net message was already started", 2) end
	checkluatype(name, TYPE_STRING)

	netStarted = true
	netSize = 8*8 -- 8 byte overhead
	netData = {}
	plyStreams:cleanupPlaceholders(instance)

	write.string(name)
end

--- Send a net message from client->server, or server->client.
-- @shared
-- @param Player|table|nil target On server-side: Optional target location to send the net message to, can be a player or table of players, or nil to broadcast to all players; On client-side: This argument is ignored, it will send to the server.
-- @param boolean? unreliable Optional. Whether it's more important for the message to actually reach its destination (false), or reach it as fast as possible (true). Default is false.
function net_library.send(target, unreliable)
	if unreliable~=nil then checkluatype(unreliable, TYPE_BOOL) end
	if not netStarted then SF.Throw("net message not started", 2) end

	table.Empty(netRecipients)
	if SERVER and target then
		checkluatype(target, TYPE_TABLE)
		if debug.getmetatable(target)==instance.Types.Player then
			netRecipients[1] = instance.Types.Player.Unwrap(target)
		else
			for i, pl in ipairs(target) do
				netRecipients[i] = instance.Types.Player.Unwrap(pl)
			end
		end
	end

	if netSize > netMax then SF.Throw("Net message size is too large! (Should be less than "..netMax.."): "..netSize, 2) end
	netBurst:use(instance.player, netSize)
	local ok, err = pcall(net_write, unreliable)

	if ok then
		if SERVER then
			if netRecipients[1] then
				net.Send(netRecipients)
			else
				net.Broadcast()
			end
		else
			net.SendToServer()
		end
		instance:checkCpu()
	else
		net.Abort()
		instance:checkCpu()
		SF.Throw(tostring(err), 2)
	end
end

if SERVER then
	--- Send net message to all players within the visible area of a vector
	-- @server
	-- @param Vector pos A vector within the PVS area to send a message
	-- @param boolean? unreliable Optional. Whether it's more important for the message to actually reach its destination (false), or reach it as fast as possible (true). Default is false.
	function net_library.sendPVS(pos, unreliable)
		if not netStarted then SF.Throw("net message not started", 2) end
		pos = vunwrap1(pos)

		if netSize > netMax then SF.Throw("Net message size is too large! (Should be less than "..netMax.."): "..netSize, 2) end
		netBurst:use(instance.player, netSize)
		net_write(unreliable)
		local ok, err = pcall(net.SendPVS, pos)
		if ok then
			instance:checkCpu()
		else
			net.Abort()
			instance:checkCpu()
			SF.Throw(tostring(err), 2)
		end
	end
end

--- Aborts the current net message so that a new one can be started.
-- @class function
-- @name net_library.abort
net_library.abort = net_reset

--- Writes an object to a net message automatically typing it
-- @shared
-- @param any v The object to write
-- @return number Returns the size of the data in bytes
function net_library.writeType(v)
	if not netStarted then SF.Throw("net message not started", 2) end

	local str = util.Compress(SF.TableToString({v}, instance))
	write.uint(#str, 32)
	write.data(str, #str)
	return #str
end

--- Reads an object from a net message automatically typing it
--- Will throw an error if invalid type is read. Make sure to pcall it
-- @shared
-- @return any The object
function net_library.readType()
	return SF.StringToTable(util.Decompress(net.ReadData(net.ReadUInt(32)), netMax), instance)[1]
end

--- Writes a table to a net message automatically typing it.
-- @shared
-- @param table t The table to write
-- @return number Returns the size of the data in bytes
function net_library.writeTable(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	checkluatype(t, TYPE_TABLE)

	local str = util.Compress(SF.TableToString(t, instance))
	write.uint(#str, 32)
	write.data(str, #str)
	return #str
end

--- Reads an table from a net message automatically typing it
--- Will throw an error if invalid type is read. Make sure to pcall it
-- @shared
-- @return table The table
function net_library.readTable()
	return SF.StringToTable(util.Decompress(net.ReadData(net.ReadUInt(32)), netMax), instance)
end

--- Writes a string to the net message. Null characters will terminate the string.
-- @shared
-- @param string t The string to be written
function net_library.writeString(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	checkluatype(t, TYPE_STRING)
	write.string(t)
end

--- Reads a string from the net message
-- @shared
-- @return string The string that was read
function net_library.readString()
	return net.ReadString()
end

--- Writes string containing null characters to the net message
-- @shared
-- @param string t The string to be written
-- @param number n How much of the string to write, can't exceed 64000 or the string's length
function net_library.writeData(t, n)
	if not netStarted then SF.Throw("net message not started", 2) end

	checkluatype(t, TYPE_STRING)
	checkluatype(n, TYPE_NUMBER)

	write.data(t, n)
end

--- Reads a string from the net message
-- @shared
-- @param number n How many characters are in the data
-- @return string The string that was read
function net_library.readData(n)
	checkluatype(n, TYPE_NUMBER)
	n = math.Clamp(n, 0, netMax)
	return net.ReadData(n)
end

--- Streams up to 64MB strings. Anything over 20MB with compression enabled will throw cpu quota
-- @shared
-- @param string str The string to be written
-- @param boolean? compress Compress the data. True by default
function net_library.writeStream(str, compress)
	if not netStarted then SF.Throw("net message not started", 2) end
	checkluatype(str, TYPE_STRING)
	if #str == 0 then SF.Throw("String is empty!", 2) end
	if #str > 64e6 then SF.Throw("String is too long!", 2) end

	if not plyStreams:canWriteStream() then SF.Throw("Too many active writeStreams!", 2) end
	write.stream(plyStreams:addWriteStream(instance, str, compress == false))
end

--- Reads a large string stream from the net message.
-- @shared
-- @param function cb Callback to run when the stream is finished. The first parameter in the callback is the data. Will be nil if transfer fails or is cancelled
function net_library.readStream(cb)
	checkluatype(cb, TYPE_FUNCTION)
	if plyStreams.readStream then SF.Throw("The previous stream must finish before reading another.", 2) end

	local ply
	if SERVER then
		if not instance.data.net.ply then SF.Throw("net.readStream must be used from a net hook or receive!", 2) end
		ply = instance.data.net.ply
	end

	local ok, stream = pcall(net.ReadStream, ply, function(data)
		plyStreams.readStream = false
		instance:runFunction(cb, data)
	end)

	if not (ok and stream) then SF.Throw("net.ReadStream failed!", 2) end

	plyStreams:addReadStream(instance, stream)
end

--- Cancels a currently running readStream
-- @shared
function net_library.cancelStream()
	if not plyStreams.readStream then SF.Throw("Not currently reading a stream.", 2) end
	plyStreams:cancelReadStream()
end

--- Returns the progress of a running readStream
-- @shared
-- @return number The progress ratio 0-1
function net_library.getStreamProgress()
	if not plyStreams.readStream then SF.Throw("Not currently reading a stream.", 2) end
	return plyStreams.readStream[2]:GetProgress()
end

--- Writes an integer to the net message
-- @shared
-- @param number t The integer to be written
-- @param number n The amount of bits the integer consists of
function net_library.writeInt(t, n)
	if not netStarted then SF.Throw("net message not started", 2) end
	checkluatype(t, TYPE_NUMBER)
	checkluatype(n, TYPE_NUMBER)
	n = math.floor(n)
	if n<1 or n>32 then SF.Throw("Invalid int size should be 1-32: "..n, 2) end
	write.int(t, n)
end

--- Reads an integer from the net message
-- @shared
-- @param number n The amount of bits to read
-- @return number The integer that was read
function net_library.readInt(n)
	checkluatype(n, TYPE_NUMBER)
	n = math.floor(n)
	if n<1 or n>32 then SF.Throw("Invalid int size should be 1-32: "..n, 2) end
	return net.ReadInt(n)
end

--- Writes an unsigned integer to the net message
-- @shared
-- @param number t The integer to be written
-- @param number n The amount of bits the integer consists of. Should not be greater than 32
function net_library.writeUInt(t, n)
	if not netStarted then SF.Throw("net message not started", 2) end
	checkluatype(t, TYPE_NUMBER)
	checkluatype(n, TYPE_NUMBER)
	n = math.floor(n)
	if n<1 or n>32 then SF.Throw("Invalid int size should be 1-32: "..n, 2) end
	write.uint(t, n)
end

--- Reads an unsigned integer from the net message
-- @shared
-- @param number n The amount of bits to read
-- @return number The unsigned integer that was read
function net_library.readUInt(n)
	checkluatype(n, TYPE_NUMBER)
	n = math.floor(n)
	if n<1 or n>32 then SF.Throw("Invalid int size (should be 1-32): "..n, 2) end
	return net.ReadUInt(n)
end

--- Writes an unsigned 64-bit integer to the net message
-- @shared
-- @param string t The 64-bit integer written as a string because lua numbers can't hold 64-bit ints
function net_library.writeUInt64(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	checkluatype(t, TYPE_STRING)
	write.uint64(t)
end

--- Reads an unsigned 64-bit integer from the net message
-- @shared
-- @return string The unsigned integer that was read, as a string
function net_library.readUInt64()
	return net.ReadUInt64()
end

--- Writes a bit to the net message
-- @shared
-- @param number t The bit to be written. (0 for false, 1 (or anything) for true)
function net_library.writeBit(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	checkluatype(t, TYPE_NUMBER)
	write.uint(t, 1)
end

--- Reads a bit from the net message
-- @shared
-- @return number The bit that was read. (0 for false, 1 for true)
function net_library.readBit()
	return net.ReadBit()
end

--- Writes a boolean to the net message
-- @shared
-- @param boolean t The bit to be written.
function net_library.writeBool(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	checkluatype(t, TYPE_BOOL)
	write.bool(t)
end

--- Reads a boolean from the net message
-- @shared
-- @return boolean The boolean that was read.
function net_library.readBool()
	return net.ReadBool()
end

--- Writes a double to the net message
-- @shared
-- @param number t The double to be written
function net_library.writeDouble(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	checkluatype(t, TYPE_NUMBER)
	write.double(t)
end

--- Reads a double from the net message
-- @shared
-- @return number The double that was read
function net_library.readDouble()
	return net.ReadDouble()
end

--- Writes a float to the net message
-- @shared
-- @param number t The float to be written
function net_library.writeFloat(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	checkluatype(t, TYPE_NUMBER)
	write.float(t)
end

--- Reads a float from the net message
-- @shared
-- @return number The float that was read
function net_library.readFloat()
	return net.ReadFloat()
end

--- Writes an angle to the net message
-- @shared
-- @param Angle t The angle to be written
function net_library.writeAngle(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	local x, y, z = t[1], t[2], t[3]
	checkluatype(x, TYPE_NUMBER) checkluatype(y, TYPE_NUMBER) checkluatype(z, TYPE_NUMBER)
	write.float(x) write.float(y) write.float(z)
end

--- Reads an angle from the net message
-- @shared
-- @return Angle The angle that was read
function net_library.readAngle()
	return awrap(Angle(net.ReadFloat(), net.ReadFloat(), net.ReadFloat()))
end

--- Writes an vector to the net message. Has significantly lower precision than writeFloat
-- @shared
-- @param Vector t The vector to be written
function net_library.writeVector(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	local x, y, z = t[1], t[2], t[3]
	checkluatype(x, TYPE_NUMBER) checkluatype(y, TYPE_NUMBER) checkluatype(z, TYPE_NUMBER)
	write.float(x) write.float(y) write.float(z)
end

--- Reads a vector from the net message
-- @shared
-- @return Vector The vector that was read
function net_library.readVector()
	return vwrap(Vector(net.ReadFloat(), net.ReadFloat(), net.ReadFloat()))
end

--- Writes an matrix to the net message
-- @shared
-- @param VMatrix t The matrix to be written
function net_library.writeMatrix(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	local vals = {munwrap(t):Unpack()}
	for i=1, 16 do
		write.float(vals[i])
	end
end

--- Reads a matrix from the net message
-- @shared
-- @return VMatrix The matrix that was read
function net_library.readMatrix()
	local m = Matrix()
	m:SetUnpacked(net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat(), net.ReadFloat())
	return mwrap(m)
end

--- Writes an color to the net message
-- @shared
-- @param Color t The color to be written
function net_library.writeColor(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	local r, g, b, a = t.r, t.g, t.b, t.a
	checkluatype(r, TYPE_NUMBER) checkluatype(g, TYPE_NUMBER) checkluatype(b, TYPE_NUMBER) checkluatype(a, TYPE_NUMBER)
	write.uint(r, 8) write.uint(g, 8) write.uint(b, 8) write.uint(a, 8)
end

--- Reads a color from the net message
-- @shared
-- @return Color The color that was read
function net_library.readColor()
	return setmetatable({net.ReadUInt(8), net.ReadUInt(8), net.ReadUInt(8), net.ReadUInt(8)}, col_meta)
end

--- Writes an entity to the net message
-- @shared
-- @param Entity t The entity to be written
function net_library.writeEntity(t)
	if not netStarted then SF.Throw("net message not started", 2) end
	local ent = eunwrap(t)
	write.uint(ent:EntIndex(), 16)
	write.uint(ent:GetCreationID(), 32)
end

--- Reads an entity from the net message
-- @shared
-- @param function? callback (Client only) optional callback to be ran whenever the entity becomes valid; returns nothing if this is used. The callback passes the entity if it succeeds or nil if it fails.
-- @return Entity? The entity that was read or nil if callback used
function net_library.readEntity(callback)
	local index = net.ReadUInt(16)
	local creationindex = net.ReadUInt(32)
	if callback ~= nil and CLIENT then
		checkluatype(callback, TYPE_FUNCTION)
		if not SF.WaitForEntity:checkCount(128) then SF.Throw("Too many callbacks for entity index!: "..index, 2) end
		SF.WaitForEntity:add(index, creationindex, function(ent)
			if ent ~= nil then ent = instance.WrapObject(ent) end
			instance:runFunction(callback, ent)
		end)
	else
		return instance.WrapObject(Entity(index))
	end
end

--- Like glua net.Receive, adds a callback that is called when a net message with the matching name is received. If this happens, the net hook won't be called.
-- @shared
-- @param string name The name of the net message
-- @param function func The callback or nil to remove callback. (len - length of the net message, ply - player that sent it or nil if clientside)
function net_library.receive(name, func)
	checkluatype(name, TYPE_STRING)
	if func~=nil then checkluatype(func, TYPE_FUNCTION) end
	netReceives[name] = func
end

--- Returns available bandwidth in bytes
-- @return number Number of bytes that can be sent
function net_library.getBytesLeft()
	return math.floor((netBurst:check(instance.player) - netSize)/8)
end

--- Returns available bandwidth in bits
-- @return number Number of bits that can be sent
function net_library.getBitsLeft()
	return math.floor(netBurst:check(instance.player) - netSize) -- Flooring, because the value can be decimal
end

--- Returns whether or not the library is currently reading data from a stream
-- @return boolean Whether we're currently reading data from a stream
-- @return boolean Whether we're currently writing data to a stream
function net_library.isStreaming()
	return plyStreams:isReading(), plyStreams:isWriting()
end

--- Returns whether a readStream can be initiated
-- @return boolean Whether a readStream can be initiated
function net_library.canReadStream()
	return plyStreams:canReadStream()
end

--- Returns whether a writeStream can be initiated
-- @return boolean Whether a writeStream can be initiated
-- @return number The number of active write streams
function net_library.canWriteStream()
	return plyStreams:canWriteStream()
end

end

--- Called when a net message arrives
-- @name Net
-- @class hook
-- @param string name Name of the arriving net message
-- @param number len Length of the arriving net message in bits
-- @param Player? ply On server, the player that sent the message. Nil on client.
