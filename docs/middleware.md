# Middleware

Middleware wraps every request that passes through the router with `radiant.middleware/2`,
or one handler with `radiant.wrap/2`. First added = outermost.

```gleam
radiant.new()
|> radiant.middleware(radiant.cors(radiant.default_cors()))
|> radiant.middleware(radiant.log(io.println))
|> radiant.middleware(radiant.rescue(fn(err) {
  io.println_error(string.inspect(err))
  radiant.internal_server_error()
}))
|> radiant.get("/", handler)
```

## Built-in middleware

### `cors`

```gleam
// Default: any origin, GET/POST/PUT/PATCH/DELETE, content-type + authorization, 24h cache
radiant.middleware(radiant.cors(radiant.default_cors()))

// Custom config
radiant.middleware(radiant.cors(radiant.CorsConfig(
  origins: ["https://myapp.com"],
  methods: [http.Get, http.Post],
  headers: ["content-type", "authorization", "x-api-key"],
  max_age: 3600,
)))
```

Handles `OPTIONS` preflight automatically. `Access-Control-Allow-Origin` is only emitted when
an allowed `Origin` header is present in the request. A normal OPTIONS request is passed to the
router. Every response carries `Vary: Origin`, added to any existing `Vary` value.

### `log`

```gleam
// Any fn(String) -> a works
radiant.middleware(radiant.log(io.println))

// With woof
radiant.middleware(radiant.log(fn(msg) { woof.log(logger, woof.Info, msg, []) }))
```

Logs `METHOD /path` before the handler and `METHOD /path → STATUS` after.

### `rescue`

```gleam
radiant.middleware(radiant.rescue(fn(err) {
  io.println_error(string.inspect(err))
  radiant.internal_server_error()
}))
```

Catches Erlang exceptions (panics, crashes) in handlers and returns a response instead of
crashing the process.

### `json_body`

Parse the request body as JSON and store the result in context. Returns 400 if the body is not
valid JSON or doesn't match the decoder. An empty body skips parsing for
every method, POST included: handle the missing value in the handler.

```gleam
pub fn payload_key() -> radiant.Key(CreateUser) {
  radiant.key_named("routes", "create_user")
}

let decoder = {
  use name  <- decode.field("name", decode.string)
  use email <- decode.field("email", decode.string)
  decode.success(CreateUser(name:, email:))
}

radiant.new()
|> radiant.middleware(radiant.json_body(payload_key(), decoder))
|> radiant.post("/users", fn(req) {
  case radiant.get_context(req, payload_key()) {
    // payload: CreateUser — no Dynamic, no decoding in the handler
    Ok(payload) -> radiant.created(payload.name)
    Error(_) -> radiant.bad_request_with("missing body")
  }
})
```

### `serve_static`

```gleam
let fs = radiant.FileSystem(
  read_bits: simplifile.read_bits,
  is_file: simplifile.is_file,
)

radiant.middleware(radiant.serve_static(prefix: "/assets", from: "priv/static", via: fs))
```

Strips the prefix, resolves the file path inside the directory, and serves it with MIME detection.
Only GET and HEAD are served. Falls through to the next handler if the file doesn't exist.
`from` cannot be empty. Use any IO library or an in-memory
implementation for tests.

## Custom middleware

A middleware is `fn(fn(Req) -> Response) -> fn(Req) -> Response`.

```gleam
// gleam add gleam_time
import gleam/time/duration
import gleam/time/timestamp

fn timing_middleware(next: fn(radiant.Req) -> Response(BitArray)) -> fn(radiant.Req) -> Response(BitArray) {
  fn(req) {
    let start = timestamp.system_time()
    let resp = next(req)
    let elapsed =
      timestamp.difference(start, timestamp.system_time())
      |> duration.to_milliseconds
    resp |> radiant.with_header("x-response-time", int.to_string(elapsed) <> "ms")
  }
}

router |> radiant.middleware(timing_middleware)
```

### Route-specific middleware

Use `wrap` when only one route needs a middleware:

```gleam
let create_user =
  radiant.wrap(
    radiant.json_body(payload_key(), user_decoder),
    fn(req) {
      case radiant.get_context(req, payload_key()) {
        Ok(user) -> radiant.created(user.name)
        Error(_) -> radiant.bad_request_with("missing body")
      }
    },
  )

router
|> radiant.post("/users", create_user)
|> radiant.get("/health", health_handler)
```

This keeps JSON parsing off unrelated routes and also works well for route-specific
authentication or authorization.

## Context key namespacing

`radiant.key("user")` is backed by the string `"user"`. If two middlewares call `key("user")`
but expect different types, they overwrite each other, and reading the value with the wrong type
can crash the handler.

**Always use namespaced key names:**

```gleam
// Bad — collides with any other "user" key
pub fn user_key() -> radiant.Key(User) {
  radiant.key("user")
}

// Good — module-qualified, collision-safe
pub fn user_key() -> radiant.Key(User) {
  radiant.key_named("auth_middleware", "user")
}

pub fn session_key() -> radiant.Key(Session) {
  radiant.key_named("session_middleware", "session")
}

pub fn payload_key() -> radiant.Key(CreateUser) {
  radiant.key_named("routes", "create_user")
}
```

This matters most when you mix application and third-party middleware. `Key(a)` protects the
value type, but the runtime identity is still the string name.
