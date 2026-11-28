--!strict
--[[
	Retry

	Calls a function that can error (DataStores, teleports, HTTP) a few times with
	exponential backoff: 1 s, 2 s, 4 s... Returns `true, result` on success, or
	`false, lastError` once every attempt has failed.
]]

local Retry = {}

function Retry.call<T>(fn: () -> T, attempts: number?, baseDelay: number?): (boolean, T | string)
	local tries = math.max(1, attempts or 3)
	local delay = baseDelay or 1
	local lastError = "unknown error"

	for attempt = 1, tries do
		local ok, result = pcall(fn)
		if ok then
			return true, result
		end
		lastError = tostring(result)
		if attempt < tries then
			task.wait(delay * 2 ^ (attempt - 1))
		end
	end

	warn(`[Retry] gave up after {tries} attempts: {lastError}`)
	return false, lastError
end

return Retry
