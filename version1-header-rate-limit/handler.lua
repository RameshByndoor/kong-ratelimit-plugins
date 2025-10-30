local kong = kong

-- Try to load rate-limiting-advanced plugin
local RateLimitingAdvanced, rla_err
local ok_load = pcall(function()
  RateLimitingAdvanced = require "kong.plugins.rate-limiting-advanced.handler"
end)

if not ok_load or not RateLimitingAdvanced then
  kong.log.warn("Rate-limiting-advanced plugin not available, Version 1 requires it")
end

local HeaderRateLimitV1 = {}

HeaderRateLimitV1.PRIORITY = 1001
HeaderRateLimitV1.VERSION = "1.0.0"

-- Generate a unique key for resource-user combination
local function generate_identifier(resource, user)
  return string.format("%s:%s", resource or "", user or "")
end

-- Get the limit configuration for a resource-user combination
local function get_limit_config(resource, user, plugin_conf)
  local key = generate_identifier(resource, user)
  return plugin_conf.limits[key]
end

-- Check if Redis is configured
local function is_redis_configured(plugin_conf)
  return plugin_conf.redis_host ~= nil and plugin_conf.redis_port ~= nil
end

-- Prepare intermediary input for rate-limiting-advanced plugin
local function prepare_rate_limiting_config(resource, user, plugin_conf)
  local limit_config = get_limit_config(resource, user, plugin_conf)
  
  if not limit_config then
    return nil
  end

  -- Determine strategy based on Redis configuration
  local strategy = "local"
  local redis_config = nil
  
  if is_redis_configured(plugin_conf) then
    strategy = "redis"
    redis_config = {
      host = plugin_conf.redis_host,
      port = plugin_conf.redis_port,
      timeout = plugin_conf.redis_timeout,
      password = plugin_conf.redis_password,
      database = plugin_conf.redis_database,
    }
  end

  -- Create a synthetic configuration for rate-limiting-advanced
  local config = {
    strategy = strategy,
    limit = { limit_config.limit },
    window_size = { limit_config.window_size },
    window_type = { limit_config.window_type },
    -- Use header-based identifier
    identifier = "header",
    header_name = "x-rate-limit-key",
  }

  -- Add Redis config only if Redis is configured
  if redis_config then
    config.redis = redis_config
  end

  return config
end

function HeaderRateLimitV1:access(conf)
  if not RateLimitingAdvanced then
    kong.log.err("Rate-limiting-advanced plugin is not available")
    return kong.response.exit(500, { message = "Rate limiting plugin not available" })
  end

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

  -- Set a temporary header with the compound identifier
  -- This will be used by rate-limiting-advanced
  local compound_key = generate_identifier(resource, user)
  kong.service.request.set_header("x-rate-limit-key", compound_key)

  -- Prepare the rate-limiting-advanced configuration
  local rla_config = prepare_rate_limiting_config(resource, user, conf)
  
  if not rla_config then
    kong.service.request.clear_header("x-rate-limit-key")
    return
  end

  -- Create a synthetic plugin config for rate-limiting-advanced
  local synthetic_conf = {
    strategy = rla_config.strategy,
    limit = rla_config.limit,
    window_size = rla_config.window_size,
    window_type = rla_config.window_type,
    identifier = rla_config.identifier,
    header_name = rla_config.header_name,
  }

  -- Add Redis config only if Redis is configured
  if rla_config.redis then
    synthetic_conf.redis = rla_config.redis
  end

  -- Instantiate and call rate-limiting-advanced plugin
  local rla_handler = RateLimitingAdvanced:new(synthetic_conf)
  
  if not rla_handler then
    kong.log.err("Failed to instantiate rate-limiting-advanced handler")
    kong.service.request.clear_header("x-rate-limit-key")
    return
  end
  
  -- Call the access method of rate-limiting-advanced
  local ok, err = pcall(function()
    rla_handler:access(synthetic_conf)
  end)

  if not ok then
    kong.log.err("Error calling rate-limiting-advanced: ", err)
  end

  -- Clean up the temporary header
  kong.service.request.clear_header("x-rate-limit-key")
end

return HeaderRateLimitV1

