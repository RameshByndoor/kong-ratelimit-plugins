local redis = require "resty.redis"
local kong = kong
local math = math
local ngx = ngx

local HeaderRateLimitV2 = {}

HeaderRateLimitV2.PRIORITY = 1002
HeaderRateLimitV2.VERSION = "2.0.0"

-- Local in-memory storage (per worker)
local local_storage = {}

-- Check if Redis is configured
local function is_redis_configured(conf)
  return conf.redis_host ~= nil and conf.redis_port ~= nil
end

-- Generate a unique key for resource-user combination
local function generate_key(resource, user)
  return string.format("rate_limit:%s:%s", resource or "", user or "")
end

-- Get the limit configuration for a resource-user combination
local function get_limit_config(resource, user, plugin_conf)
  local key = string.format("%s:%s", resource or "", user or "")
  return plugin_conf.limits[key]
end

-- Connect to Redis
local function get_redis_connection(conf)
  local red = redis:new()
  
  red:set_timeout(conf.redis_timeout or 2000)
  
  local ok, err = red:connect(conf.redis_host, conf.redis_port)
  if not ok then
    kong.log.err("Failed to connect to Redis: ", err)
    return nil, err
  end

  if conf.redis_password then
    local auth_ok, auth_err = red:auth(conf.redis_password)
    if not auth_ok then
      kong.log.err("Failed to authenticate with Redis: ", auth_err)
      return nil, auth_err
    end
  end

  if conf.redis_database and conf.redis_database > 0 then
    local select_ok, select_err = red:select(conf.redis_database)
    if not select_ok then
      kong.log.err("Failed to select Redis database: ", select_err)
      return nil, select_err
    end
  end

  return red, nil
end

-- Release Redis connection back to pool
local function release_redis_connection(red)
  if red then
    local ok, err = red:set_keepalive(10000, 100)
    if not ok then
      kong.log.err("Failed to keepalive Redis connection: ", err)
    end
  end
end

-- Calculate window start for fixed window
local function get_fixed_window_start(window_size)
  local current_time = ngx.time()
  return math.floor(current_time / window_size) * window_size
end

-- Calculate window start for sliding window
local function get_sliding_window_start(current_time, window_size)
  return current_time - window_size
end

-- Implement fixed window rate limiting
local function fixed_window_rate_limit(red, key, limit, window_size)
  local window_start = get_fixed_window_start(window_size)
  local window_key = string.format("%s:%d", key, window_start)
  
  local current_count, err = red:get(window_key)
  if err then
    kong.log.err("Redis GET error: ", err)
    return nil, err
  end

  current_count = tonumber(current_count) or 0

  if current_count >= limit then
    return false, current_count, limit, window_size - (ngx.time() % window_size)
  end

  -- Increment counter
  local new_count, incr_err = red:incr(window_key)
  if incr_err then
    kong.log.err("Redis INCR error: ", incr_err)
    return nil, incr_err
  end

  -- Set expiration on first increment
  if new_count == 1 then
    local expire_ok, expire_err = red:expire(window_key, window_size)
    if not expire_ok then
      kong.log.err("Redis EXPIRE error: ", expire_err)
    end
  end

  return true, new_count, limit, window_size - (ngx.time() % window_size)
end

-- Implement sliding window rate limiting
local function sliding_window_rate_limit(red, key, limit, window_size)
  local current_time = ngx.time()
  local current_microtime = ngx.now() * 1000  -- milliseconds for uniqueness
  local window_start = get_sliding_window_start(current_time, window_size)
  
  -- Use Redis pipeline for atomic operations
  red:init_pipeline()
  red:zremrangebyscore(key, 0, window_start)
  red:zcard(key)
  -- Use microtime as member for uniqueness, current_time as score
  red:zadd(key, current_time, current_microtime)
  red:expire(key, window_size)
  
  local results, pipe_err = red:commit_pipeline()
  if pipe_err then
    kong.log.err("Redis pipeline error: ", pipe_err)
    return nil, pipe_err
  end

  local count = results[2]
  
  if count >= limit then
    -- Calculate when the oldest entry in the window will expire
    local oldest_result = red:zrange(key, 0, 0, "WITHSCORES")
    local remaining = window_size
    if oldest_result and #oldest_result >= 2 then
      local oldest_time = tonumber(oldest_result[2])  -- Score is at index 2
      if oldest_time then
        remaining = math.max(1, window_size - (current_time - oldest_time))
      end
    end
    return false, count, limit, remaining
  end

  return true, count, limit, window_size
end

-- Local storage fixed window rate limiting
local function local_fixed_window_rate_limit(key, limit, window_size)
  local window_start = get_fixed_window_start(window_size)
  local window_key = string.format("%s:%d", key, window_start)
  
  if not local_storage[window_key] then
    local_storage[window_key] = { count = 0, expires_at = ngx.time() + window_size }
  end

  local entry = local_storage[window_key]
  
  -- Clean up expired entries
  if entry.expires_at <= ngx.time() then
    entry.count = 0
    entry.expires_at = ngx.time() + window_size
  end

  if entry.count >= limit then
    local remaining = entry.expires_at - ngx.time()
    return false, entry.count, limit, math.max(1, remaining)
  end

  entry.count = entry.count + 1
  local remaining = entry.expires_at - ngx.time()
  return true, entry.count, limit, math.max(1, remaining)
end

-- Local storage sliding window rate limiting
local function local_sliding_window_rate_limit(key, limit, window_size)
  local current_time = ngx.time()
  local window_start = get_sliding_window_start(current_time, window_size)
  
  if not local_storage[key] then
    local_storage[key] = {}
  end

  local timestamps = local_storage[key]
  
  -- Remove expired timestamps
  local valid_timestamps = {}
  for i = 1, #timestamps do
    if timestamps[i] > window_start then
      table.insert(valid_timestamps, timestamps[i])
    end
  end
  local_storage[key] = valid_timestamps

  local count = #valid_timestamps
  
  if count >= limit then
    local oldest_time = valid_timestamps[1] or current_time
    local remaining = math.max(1, window_size - (current_time - oldest_time))
    return false, count, limit, remaining
  end

  -- Add current timestamp
  table.insert(valid_timestamps, current_time)
  local_storage[key] = valid_timestamps
  
  return true, count + 1, limit, window_size
end

function HeaderRateLimitV2:access(conf)
  local resource = kong.request.get_header(conf.resource_header)
  local user = kong.request.get_header(conf.user_header)

  if not resource or not user then
    kong.log.warn("Missing required headers: resource-header=", resource, ", user-header=", user)
    return
  end

  local limit_config = get_limit_config(resource, user, conf)
  if not limit_config then
    kong.log.debug("No limit configuration found for resource=", resource, ", user=", user)
    return
  end

  local key = generate_key(resource, user)
  local allowed, current_count, limit, remaining_time
  local window_type = limit_config.window_type or "sliding"

  -- Use Redis if configured, otherwise use local storage
  if is_redis_configured(conf) then
    local red, err = get_redis_connection(conf)
    
    if not red then
      kong.log.warn("Failed to get Redis connection: ", err, ", falling back to local storage")
      -- Fall back to local storage
      if window_type == "fixed" then
        allowed, current_count, limit, remaining_time = local_fixed_window_rate_limit(
          key, limit_config.limit, limit_config.window_size
        )
      else
        allowed, current_count, limit, remaining_time = local_sliding_window_rate_limit(
          key, limit_config.limit, limit_config.window_size
        )
      end
    else
      -- Use Redis
      if window_type == "fixed" then
        allowed, current_count, limit, remaining_time = fixed_window_rate_limit(
          red, key, limit_config.limit, limit_config.window_size
        )
      else
        allowed, current_count, limit, remaining_time = sliding_window_rate_limit(
          red, key, limit_config.limit, limit_config.window_size
        )
      end

      -- Release Redis connection
      release_redis_connection(red)
    end
  else
    -- Use local storage
    if window_type == "fixed" then
      allowed, current_count, limit, remaining_time = local_fixed_window_rate_limit(
        key, limit_config.limit, limit_config.window_size
      )
    else
      allowed, current_count, limit, remaining_time = local_sliding_window_rate_limit(
        key, limit_config.limit, limit_config.window_size
      )
    end
  end

  if allowed == nil then
    -- Error case, fail open
    kong.log.err("Rate limit check failed, allowing request")
    return
  end

  -- Set rate limit headers
  kong.response.set_header("X-RateLimit-Limit", limit)
  kong.response.set_header("X-RateLimit-Remaining", math.max(0, limit - current_count))
  kong.response.set_header("X-RateLimit-Reset", remaining_time)
  kong.response.set_header("X-RateLimit-Window-Size", limit_config.window_size)
  kong.response.set_header("X-RateLimit-Window-Type", window_type)

  if not allowed then
    return kong.response.exit(429, {
      message = "API rate limit exceeded",
      retry_after = remaining_time
    }, {
      ["X-RateLimit-Limit"] = limit,
      ["X-RateLimit-Remaining"] = 0,
      ["X-RateLimit-Reset"] = remaining_time,
      ["Retry-After"] = remaining_time,
    })
  end
end

return HeaderRateLimitV2

