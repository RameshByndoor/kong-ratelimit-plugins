# Kong Header-Based Rate Limiting Plugins

This repository contains two versions of a Kong plugin for rate limiting based on custom headers (`resource-header` and `user-header`).

## Overview

Both plugins allow you to define different rate limits for different combinations of resources and users. For example:
- `resource-header: pagevisit`, `user-header: user1` → 100 requests per window
- `resource-header: pagevisit`, `user-header: user2` → 200 requests per window
- `resource-header: scorecheck`, `user-header: user1` → 200 requests per window

## Version 1: Wrapper Around Rate-Limiting-Advanced

This version wraps the existing `rate-limiting-advanced` plugin and prepares an intermediary input based on the resource and user headers.

**Note**: Redis is optional. If Redis is not configured (no `redis_host` and `redis_port`), the plugin will use local/memory-based storage (strategy: `local`).

### Installation

1. Copy the `version1-header-rate-limit` directory to your Kong plugins directory
2. Add to `kong.conf`:
```lua
plugins = bundled,header-rate-limit-v1
```

### Configuration

**With Redis** (recommended for distributed setups):
```json
{
  "name": "header-rate-limit-v1",
  "config": {
    "resource_header": "resource-header",
    "user_header": "user-header",
    "redis_host": "127.0.0.1",
    "redis_port": 6379,
    "redis_timeout": 2000,
    "redis_password": "optional",
    "redis_database": 0,
    "limits": {
      "pagevisit:user1": {
        "limit": 100,
        "window_size": 60,
        "window_type": "sliding"
      },
      "pagevisit:user2": {
        "limit": 200,
        "window_size": 60,
        "window_type": "sliding"
      },
      "scorecheck:user1": {
        "limit": 200,
        "window_size": 60,
        "window_type": "sliding"
      }
    }
  }
}
```

**Without Redis** (uses local/memory storage):
```json
{
  "name": "header-rate-limit-v1",
  "config": {
    "resource_header": "resource-header",
    "user_header": "user-header",
    "limits": {
      "pagevisit:user1": {
        "limit": 100,
        "window_size": 60,
        "window_type": "sliding"
      }
    }
  }
}
```

### Example Usage

```bash
# Request with headers
curl -H "resource-header: pagevisit" \
     -H "user-header: user1" \
     http://localhost:8000/route1

# Request exceeding limit will return 429
```

## Version 2: Custom Implementation

This version implements custom Lua logic with optional Redis backend, providing full control over the rate limiting behavior.

**Note**: Redis is optional. If Redis is not configured (no `redis_host` and `redis_port`), the plugin will use local in-memory storage. If Redis is configured but connection fails, it will automatically fall back to local storage.

### Installation

1. Copy the `version2-header-rate-limit` directory to your Kong plugins directory
2. Add to `kong.conf`:
```lua
plugins = bundled,header-rate-limit-v2
```

### Configuration

**With Redis** (recommended for distributed setups):
```json
{
  "name": "header-rate-limit-v2",
  "config": {
    "resource_header": "resource-header",
    "user_header": "user-header",
    "redis_host": "127.0.0.1",
    "redis_port": 6379,
    "redis_timeout": 2000,
    "redis_password": "optional",
    "redis_database": 0,
    "limits": {
      "pagevisit:user1": {
        "limit": 100,
        "window_size": 60,
        "window_type": "sliding"
      },
      "pagevisit:user2": {
        "limit": 200,
        "window_size": 60,
        "window_type": "sliding"
      },
      "scorecheck:user1": {
        "limit": 200,
        "window_size": 60,
        "window_type": "sliding"
      }
    }
  }
}
```

**Without Redis** (uses local in-memory storage):
```json
{
  "name": "header-rate-limit-v2",
  "config": {
    "resource_header": "resource-header",
    "user_header": "user-header",
    "limits": {
      "pagevisit:user1": {
        "limit": 100,
        "window_size": 60,
        "window_type": "sliding"
      }
    }
  }
}
```

### Features

- **Redis Backend** (Optional): Uses Redis for distributed rate limiting when configured
- **Local Storage Fallback**: Automatically falls back to in-memory storage if Redis is not configured or unavailable
- **Window Types**: Supports both `fixed` and `sliding` window types
- **Response Headers**: Sets standard rate limit headers:
  - `X-RateLimit-Limit`: The rate limit
  - `X-RateLimit-Remaining`: Remaining requests in the window
  - `X-RateLimit-Reset`: Time until the window resets
  - `X-RateLimit-Window-Size`: Size of the window in seconds
  - `X-RateLimit-Window-Type`: Type of window (fixed/sliding)
  - `Retry-After`: Time to wait before retrying (when rate limited)

### Example Usage

```bash
# Request with headers
curl -H "resource-header: pagevisit" \
     -H "user-header: user1" \
     http://localhost:8000/route1

# Response headers when within limit:
# X-RateLimit-Limit: 100
# X-RateLimit-Remaining: 99
# X-RateLimit-Reset: 60
# X-RateLimit-Window-Size: 60
# X-RateLimit-Window-Type: sliding

# Response when rate limited (429):
# X-RateLimit-Limit: 100
# X-RateLimit-Remaining: 0
# X-RateLimit-Reset: 30
# Retry-After: 30
```

## Configuration Format

The `limits` map uses keys in the format `resource:user` and values with:
- `limit`: Maximum number of requests allowed in the window (required, > 0)
- `window_size`: Size of the time window in seconds (required, > 0, default: 60)
- `window_type`: Either `"fixed"` or `"sliding"` (required, default: "sliding")

## Requirements

- Kong Gateway 1.0+
- Redis server (optional, for distributed storage backend)
- Lua Redis client (usually bundled with OpenResty/Kong, only needed if using Redis)

## Differences Between Versions

| Feature | Version 1 | Version 2 |
|---------|-----------|-----------|
| Implementation | Wraps rate-limiting-advanced | Custom Lua implementation |
| Dependencies | Requires rate-limiting-advanced plugin | Standalone |
| Control | Limited by underlying plugin | Full control |
| Performance | May have overhead from wrapper | Optimized for use case |
| Maintenance | Depends on Kong updates | Independent |

## Testing

To test the plugins:

1. Start Kong with Redis
2. Create a route and apply the plugin
3. Send requests with `resource-header` and `user-header`
4. Verify rate limiting behavior

```bash
# Test rate limit
for i in {1..101}; do
  curl -H "resource-header: pagevisit" \
       -H "user-header: user1" \
       http://localhost:8000/route1
done
```

