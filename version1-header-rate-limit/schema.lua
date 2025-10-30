local typedefs = require "kong.db.schema.typedefs"

return {
  name = "header-rate-limit-v1",
  fields = {
    { consumer = typedefs.no_consumer },
    { protocols = typedefs.protocols_http },
    { config = {
        type = "record",
        fields = {
          { limits = {
              type = "map",
              keys = { type = "string" },
              values = {
                type = "record",
                fields = {
                  { limit = { type = "number", required = true, gt = 0 } },
                  { window_size = { type = "number", required = true, default = 60, gt = 0 } },
                  { window_type = { type = "string", required = true, default = "sliding", one_of = { "fixed", "sliding" } } },
                },
              },
            },
          },
          { resource_header = { type = "string", required = true, default = "resource-header" } },
          { user_header = { type = "string", required = true, default = "user-header" } },
          { redis_host = { type = "string" } },
          { redis_port = { type = "number" } },
          { redis_timeout = { type = "number", default = 2000 } },
          { redis_password = { type = "string" } },
          { redis_database = { type = "number", default = 0 } },
        },
      },
    },
  },
}

