-- HTTP client for bluelink_bridge.py (see bridge/ folder)
local cosock = require "cosock"
local http = cosock.asyncify "socket.http"
local ltn12 = require "ltn12"
local json = require "st.json"

-- socket.http ignores a per-request timeout; this module-level value is what it uses.
-- Commands are queued by the bridge (202), so every call returns quickly.
http.TIMEOUT = 5

local M = {}

M.DEFAULT_IP = "192.168.1.17"
M.DEFAULT_PORT = 8081

function M.config(device)
  local prefs = (device and device.preferences) or {}
  local ip = prefs.bridgeIp
  if ip == nil or ip == "" then ip = M.DEFAULT_IP end
  local port = tonumber(prefs.bridgePort) or M.DEFAULT_PORT
  local key = prefs.bridgeKey
  if key == "" then key = nil end
  return ip, port, key
end

function M.key(ip, port)
  return ip .. ":" .. tostring(port)
end

--- Returns status code and decoded JSON (or nil); on transport error returns nil, err.
function M.request(method, ip, port, path, payload, api_key)
  local chunks = {}
  local body = payload and json.encode(payload) or nil
  local headers = {}
  if api_key then headers["X-Bridge-Key"] = api_key end
  local req = {
    url = string.format("http://%s:%d%s", ip, port, path),
    method = method,
    sink = ltn12.sink.table(chunks),
    headers = headers,
  }
  if body then
    headers["Content-Type"] = "application/json"
    headers["Content-Length"] = tostring(#body)
    req.source = ltn12.source.string(body)
  end
  local ok, code = http.request(req)
  if not ok or type(code) ~= "number" then
    return nil, code
  end
  local decoded_ok, decoded = pcall(json.decode, table.concat(chunks))
  return code, decoded_ok and decoded or nil
end

return M
