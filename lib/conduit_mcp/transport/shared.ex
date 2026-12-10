defmodule ConduitMcp.Transport.Shared do
  @moduledoc """
  The single implementation of everything `ConduitMcp.Transport.StreamableHTTP`
  and `ConduitMcp.Transport.SSE` have in common.

  Keeping one implementation is what keeps the transports from diverging: a
  feature added to one router (the `:oauth` auth strategy,
  `/.well-known/oauth-protected-resource`, the `mcp-protocol-version` header)
  exists on the other by construction.

  `use ConduitMcp.Transport.Shared` therefore generates, in both routers:

    * the `Plug.Router` pipeline up to the transport-specific plugs,
    * `init/1` and `call/2`,
    * the shared plug functions (`add_cors_headers`, `rate_limit_before_auth`,
      `authenticate`, `rate_limit`, `parse_body`, `classify_era`,
      `message_rate_limit`),

  and `shared_routes/0` generates the shared routes (`options _`,
  `get "/health"`, `get "/.well-known/oauth-protected-resource"`, `match _`).
  No function body exists in both transports.

  ## Pipeline order

  Authenticate, rate limit, parse the body, classify the era, then
  `message_rate_limit`. The body is read only once a request has passed
  authentication and `:rate_limit`, so a rejected request costs no body read
  and no JSON decoding: its response closes the connection rather than let
  Bandit drain the unread body. With `rate_limit: [before_auth: true]` the same
  limiter runs before authentication instead, so failed authentications are
  counted too.

  ## Protocol eras

  `classify_era` runs on POST and DELETE after `authenticate`, `rate_limit`
  and the body parser, and before `message_rate_limit`, so a request it
  rejects is never counted against the client. It runs
  `ConduitMcp.Plugs.HeaderValidation`, which classifies the body
  (`ConduitMcp.Era.classify/2`): a modern request has its
  `ConduitMcp.Ctx` stored and its request-metadata headers validated (any
  rejection is HTTP 400); a legacy request whose `MCP-Protocol-Version`
  header names an unsupported version is answered 400 (`initialize`
  excepted). `dispatch_post/2` then dispatches each era its own way.

  ## Plugs are resolved once

  `init/1` resolves `:auth`, `:rate_limit` and `:message_rate_limit` into
  `{module, initialised_opts}` pairs, and builds the body parser's options
  from `:max_body_bytes` and `:max_parse_heap_size`, so `call/2` is
  `mod.call(conn, opts)` and no plug's `init/1` runs per request. It also
  validates the shape of `:cors_origin`, `:allowed_origins`,
  `:max_body_bytes`, `:max_parse_heap_size` and
  `rate_limit: [before_auth: ...]`, so a misconfiguration raises
  `ArgumentError` at boot rather than failing on every request.
  `ConduitMcp.Plugs.OAuth`'s `init/1` in particular is where an unusable OAuth
  configuration is reported as a configuration error rather than a 401.

  ## Callbacks in transport options must be remote captures

  `Plug.Router.forward/2` runs the transport's `init/1` at compile time and
  escapes the result into the router module. An anonymous function
  (`fn conn -> ... end`) or a local capture in the options — for example a
  rate limiter's `:key_func` — cannot be escaped, so the router fails to
  compile. Use a remote capture such as `&MyApp.RateKeys.by_user/1`.

  ## Deliberate asymmetries

  Anything the two transports genuinely do differently is listed in their own
  moduledocs with a reason, so that no asymmetry is accidental.
  """

  require Logger

  alias ConduitMcp.Ctx
  alias ConduitMcp.Handler
  alias ConduitMcp.Handler.Common
  alias ConduitMcp.OptionalDeps
  alias ConduitMcp.Plugs
  alias ConduitMcp.Protocol
  alias ConduitMcp.Reflect
  alias ConduitMcp.StreamSpec
  alias ConduitMcp.Subscriptions
  alias ConduitMcp.Transport.ResponseStream

  import Plug.Conn

  @typedoc "A plug resolved at `init/1` time: the module and its initialised options."
  @type resolved_plug :: {module(), term()} | nil

  @doc """
  Generates the shared `Plug.Router` pipeline, `init/1`, `call/2` and the
  shared plug functions.

  Options:

    * `:extra_plugs` — plug names to insert between `:message_rate_limit` and
      `:dispatch` (StreamableHTTP uses this for `:validate_session`).
  """
  defmacro __using__(opts) do
    extra_plugs = Keyword.get(opts, :extra_plugs, [])

    quote do
      use Plug.Router

      require Logger

      alias ConduitMcp.Transport.Shared

      plug(Plug.Logger)
      plug(ConduitMcp.Plugs.SecurityHeaders)
      plug(ConduitMcp.Plugs.OriginValidation)
      plug(:add_cors_headers)
      plug(:match)
      # Exactly one of `:rate_limit_before_auth` and `:rate_limit` is set
      # (`rate_limit: [before_auth: true]` picks the first).
      plug(:rate_limit_before_auth)
      plug(:authenticate)
      plug(:rate_limit)
      # After authentication and rate limiting, so a rejected request costs no
      # body read; before `:classify_era`, `:message_rate_limit` and the
      # handlers, which read `conn.body_params`.
      plug(:parse_body)
      # Before `:message_rate_limit`, so a request rejected for its era
      # metadata or headers is never counted against the client.
      plug(:classify_era)
      plug(:message_rate_limit)

      for extra <- unquote(extra_plugs) do
        plug(extra)
      end

      plug(:dispatch)

      @impl Plug
      def init(opts), do: Shared.init(opts, __MODULE__)

      @impl Plug
      def call(conn, opts) do
        conn
        |> Shared.put_private(opts)
        |> Shared.close_if_body_left_unread()
        |> super(opts)
      end

      @doc false
      # Transport-specific `conn.private` entries merged on top of the shared
      # ones. Called once, from `init/1`, so it is also where a transport
      # rejects a malformed option of its own: raise `ArgumentError` here and
      # the misconfiguration fails at boot. Override to add your own.
      def __transport_private__(_opts), do: %{}

      defoverridable __transport_private__: 1

      defp add_cors_headers(conn, _opts), do: Shared.add_cors_headers(conn)

      defp rate_limit_before_auth(conn, _opts),
        do: Shared.run_plug(conn, :rate_limit_before_auth_plug)

      defp authenticate(conn, _opts), do: Shared.authenticate(conn)
      defp rate_limit(conn, _opts), do: Shared.run_plug(conn, :rate_limit_plug)
      defp parse_body(conn, _opts), do: Shared.parse_body(conn)
      defp classify_era(conn, _opts), do: Shared.classify_era(conn)

      defp message_rate_limit(conn, _opts),
        do: Shared.run_plug(conn, :message_rate_limit_plug)
    end
  end

  @doc """
  Generates the routes both transports serve: the CORS preflight catch-all,
  `GET /health`, the RFC 9728 protected-resource metadata endpoint, and the
  404 catch-all.

  Call this **last** in the router — `match _` must be the final route.
  """
  defmacro shared_routes do
    quote do
      # CORS preflight. Terminates every OPTIONS in the router before any MCP
      # handler, so a preflight can never bypass auth.
      options _ do
        send_resp(var!(conn), 200, "")
      end

      get "/health" do
        ConduitMcp.Transport.Shared.send_json(var!(conn), 200, %{status: "ok"})
      end

      # OAuth Protected Resource Metadata (RFC 9728). Served by both
      # transports: a client that discovers the SSE endpoint needs the same
      # metadata to find the authorization server.
      get "/.well-known/oauth-protected-resource" do
        ConduitMcp.Transport.Shared.oauth_protected_resource(var!(conn))
      end

      match _ do
        send_resp(var!(conn), 404, "Not found")
      end
    end
  end

  # --- init/1 -----------------------------------------------------------

  @doc """
  Validates and resolves transport options once, at `init/1`.

  Returns the options with `:auth_config`, `:auth_plug`, `:rate_limit_plug`,
  `:rate_limit_before_auth_plug`, `:message_rate_limit_plug` and
  `:shared_private` added. `:shared_private` also carries the body parser's
  options and the transport's own `__transport_private__/1` entries, so an
  invalid transport-specific option raises here too.
  """
  @spec init(keyword(), module()) :: keyword()
  def init(opts, transport) do
    server_module = Keyword.get(opts, :server_module)

    if is_nil(server_module) do
      raise ArgumentError, "server_module is required"
    end

    validate_cors_origin!(Keyword.get(opts, :cors_origin))
    validate_allowed_origins!(Keyword.get(opts, :allowed_origins))
    validate_instructions!(Keyword.get(opts, :instructions))
    warn_if_origins_unset(opts, transport)

    endpoint_config = endpoint_config(server_module)
    auth_config = Keyword.get(opts, :auth) || Keyword.get(endpoint_config, :auth)

    rate_limit_config =
      Keyword.get(opts, :rate_limit) || Keyword.get(endpoint_config, :rate_limit)

    message_rate_limit_config =
      Keyword.get(opts, :message_rate_limit) ||
        Keyword.get(endpoint_config, :message_rate_limit)

    {rate_limit_plug, rate_limit_before_auth_plug} = resolve_rate_limit(rate_limit_config)

    opts
    |> Keyword.put(:auth_config, auth_config)
    |> Keyword.put(:auth_plug, resolve_auth_plug(auth_config))
    |> Keyword.put(:rate_limit_plug, rate_limit_plug)
    |> Keyword.put(:rate_limit_before_auth_plug, rate_limit_before_auth_plug)
    |> Keyword.put(
      :message_rate_limit_plug,
      resolve_plug(Plugs.MessageRateLimit, message_rate_limit_config)
    )
    |> then(&Keyword.put(&1, :shared_private, shared_private(&1, endpoint_config, transport)))
  end

  # `rate_limit: [before_auth: true]` runs the same limiter before
  # `:authenticate` instead of after it. `ConduitMcp.Plugs.RateLimit.init/1`
  # ignores the key.
  defp resolve_rate_limit(nil), do: {nil, nil}

  defp resolve_rate_limit(config) do
    case Keyword.get(config, :before_auth, false) do
      false ->
        {resolve_plug(Plugs.RateLimit, config), nil}

      true ->
        {nil, resolve_plug(Plugs.RateLimit, config)}

      other ->
        raise ArgumentError,
              ":before_auth (under :rate_limit) must be a boolean; got #{inspect(other)}"
    end
  end

  # `:allowed_origins` accepts a *list* and is documented two bullets above
  # `:cors_origin` in both transports, so passing a list here is a natural
  # mistake. `put_resp_header/3` is guarded on a binary value, so without this
  # the mistake is a FunctionClauseError on every request instead of a
  # configuration error at boot — which is the whole point of resolving
  # configuration in `init/1`.
  defp validate_cors_origin!(nil), do: :ok
  defp validate_cors_origin!(origin) when is_binary(origin), do: :ok

  defp validate_cors_origin!(origin) do
    raise ArgumentError,
          ":cors_origin must be a single header value (a string) or nil; got " <>
            "#{inspect(origin)}. Note that :allowed_origins — not :cors_origin — is the " <>
            "option that accepts a list."
  end

  # `ConduitMcp.Plugs.OriginValidation` reads this value on every request, so
  # an unsupported shape is caught here, once, rather than failing closed with
  # a log line per request.
  @allowed_origins_shapes "a list of strings, a bare string, a Regex, or \"*\""

  defp validate_allowed_origins!(nil), do: :ok
  defp validate_allowed_origins!(origin) when is_binary(origin), do: :ok
  defp validate_allowed_origins!(%Regex{}), do: :ok

  defp validate_allowed_origins!(origins) when is_list(origins) do
    cond do
      Enum.all?(origins, &is_binary/1) ->
        :ok

      # List entries are compared with `in`, so a Regex inside a list would
      # never match any origin.
      Enum.any?(origins, &is_struct(&1, Regex)) ->
        raise ArgumentError,
              ":allowed_origins must be #{@allowed_origins_shapes}; a list may hold only " <>
                "strings. To match by pattern, pass a single Regex; got #{inspect(origins)}"

      true ->
        raise_allowed_origins!(origins)
    end
  end

  defp validate_allowed_origins!(origins), do: raise_allowed_origins!(origins)

  defp raise_allowed_origins!(origins) do
    raise ArgumentError,
          ":allowed_origins must be #{@allowed_origins_shapes}; got #{inspect(origins)}"
  end

  defp validate_instructions!(nil), do: :ok
  defp validate_instructions!(instructions) when is_binary(instructions), do: :ok

  defp validate_instructions!(instructions) do
    raise ArgumentError, ":instructions must be a string or nil; got #{inspect(instructions)}"
  end

  @doc """
  Reads a `use ConduitMcp.Endpoint` server's compile-time config, which both
  transports use as defaults for options not passed explicitly.
  """
  @spec endpoint_config(module() | nil) :: keyword()
  def endpoint_config(nil), do: []

  def endpoint_config(server_module) do
    if Code.ensure_loaded?(server_module) and
         function_exported?(server_module, :__endpoint_config__, 0) do
      server_module.__endpoint_config__()
    else
      []
    end
  end

  @doc """
  Resolves an auth configuration into `{module, initialised_opts}`.

  `strategy: :oauth` needs `ConduitMcp.Plugs.OAuth`, which is compiled only
  when `:joken` was available when `:conduit_mcp` itself was built. When it is
  missing this raises `ConduitMcp.OptionalDependencyError` naming both the
  dependency and `mix deps.compile conduit_mcp --force`, rather than letting
  the request fall through to `ConduitMcp.Plugs.Auth`'s catch-all and 401.

  Returns `nil` when no auth is configured.
  """
  @spec resolve_auth_plug(keyword() | nil) :: resolved_plug()
  def resolve_auth_plug(nil), do: nil

  def resolve_auth_plug(auth_config) do
    if Keyword.get(auth_config, :strategy) == :oauth do
      mod = OptionalDeps.oauth_plug!()

      # apply/3 keeps the compiler from resolving the (conditionally
      # compiled) OAuth plug at compile time — a bare consumer build has
      # no such module and must not emit an undefined-function warning.
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      {mod, apply(mod, :init, [auth_config])}
    else
      {Plugs.Auth, Plugs.Auth.init(auth_config)}
    end
  end

  @doc false
  @spec resolve_plug(module(), keyword() | nil) :: resolved_plug()
  def resolve_plug(_mod, nil), do: nil
  def resolve_plug(mod, config), do: {mod, mod.init(config)}

  @doc """
  Warns once per boot (from `init/1`) when no Origin policy was chosen at all.

  Pass `allowed_origins: "*"` to opt out explicitly.
  """
  @spec warn_if_origins_unset(keyword(), module()) :: :ok
  def warn_if_origins_unset(opts, transport) do
    unless Keyword.has_key?(opts, :allowed_origins) do
      Logger.warning(
        "#{inspect(transport)}: no :allowed_origins configured — every request " <>
          "carrying an Origin header will be rejected with 403. Set " <>
          "allowed_origins: [\"https://yourapp.example\"] per the MCP specification, " <>
          "or allowed_origins: \"*\" to allow all origins explicitly."
      )
    end

    :ok
  end

  # The request headers an MCP client sends. A browser client cannot present
  # the session it was issued, or the negotiated version, unless the preflight
  # allows them. `Mcp-Param-*` names are tool-specific and CORS allow-headers
  # has no wildcard that holds for credentialed requests, so a server using
  # them lists them in `:cors_headers` itself.
  @default_cors_headers "content-type, authorization, mcp-session-id, mcp-protocol-version, " <>
                          "mcp-method, mcp-name"
  @default_cors_methods "GET, POST, OPTIONS"
  # The response headers a browser client must be able to read: the session
  # id it has to echo, and the version the server answered with.
  @cors_expose_headers "mcp-session-id, mcp-protocol-version"

  @default_max_body_bytes 1_000_000

  defp shared_private(opts, endpoint_config, transport) do
    shared = %{
      server_module: Keyword.get(opts, :server_module),
      allowed_origins: Keyword.get(opts, :allowed_origins),
      cors_origin: Keyword.get(opts, :cors_origin),
      cors_methods: Keyword.get(opts, :cors_methods, @default_cors_methods),
      cors_headers: Keyword.get(opts, :cors_headers, @default_cors_headers),
      auth_config: Keyword.get(opts, :auth_config),
      auth_plug: Keyword.get(opts, :auth_plug),
      rate_limit_plug: Keyword.get(opts, :rate_limit_plug),
      rate_limit_before_auth_plug: Keyword.get(opts, :rate_limit_before_auth_plug),
      message_rate_limit_plug: Keyword.get(opts, :message_rate_limit_plug),
      body_parsers: body_parsers(opts),
      server_name: Keyword.get(opts, :server_name) || Keyword.get(endpoint_config, :name),
      server_version:
        Keyword.get(opts, :server_version) || Keyword.get(endpoint_config, :version),
      # Only the transport's own option: the server module's instructions
      # (`__instructions__/0`) are the fallback, read by
      # `ConduitMcp.Discover.instructions/2`.
      instructions: Keyword.get(opts, :instructions)
    }

    shared
    |> Map.merge(stream_private(opts))
    |> Map.merge(transport.__transport_private__(opts))
  end

  # `Plug.Parsers`' options, built once. A tuple of atoms, integers and
  # MFAs, so it survives the `Macro.escape/1` that `Plug.Router.forward/2`
  # applies to init options. `:max_parse_heap_size` is passed only when set:
  # its default and its validation are `Plug.Parsers.JSON`'s.
  defp body_parsers(opts) do
    case Keyword.get(opts, :max_body_bytes, @default_max_body_bytes) do
      max when is_integer(max) and max > 0 ->
        Plug.Parsers.init(
          [parsers: [:json], json_decoder: JSON, length: max] ++
            Keyword.take(opts, [:max_parse_heap_size])
        )

      max ->
        raise ArgumentError, ":max_body_bytes must be a positive integer; got #{inspect(max)}"
    end
  end

  @stream_defaults [
    keep_alive_interval: 15_000,
    max_streams: 1_000,
    max_stream_lifetime: :timer.hours(1),
    stream_cancel_timeout: 5_000,
    max_listens_per_principal: 4,
    listen_idle_timeout: :timer.minutes(30)
  ]

  # The bounds of every SSE stream these transports hold open (see
  # `ConduitMcp.Transport.SSEStream`). Checked at boot: a non-integer
  # compares greater than every count and every deadline, so it would
  # silently disable the bound.
  defp stream_private(opts) do
    Map.new(@stream_defaults, fn {key, default} ->
      case Keyword.get(opts, key, default) do
        value when is_integer(value) and value > 0 ->
          {key, value}

        value ->
          raise ArgumentError, "#{inspect(key)} must be a positive integer; got #{inspect(value)}"
      end
    end)
  end

  # --- call/2 -----------------------------------------------------------

  @doc false
  @spec put_private(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def put_private(conn, opts) do
    %{conn | private: Map.merge(conn.private, Keyword.fetch!(opts, :shared_private))}
  end

  @doc false
  # CORS is **off by default**. `access-control-allow-origin: "*"` used to be
  # emitted on every response, which is what let a page on another origin
  # *read* the reply to a cross-origin POST — no DNS rebinding required, since
  # `options _` answers the preflight 200 and `ACAO: *` then authorises the
  # read. Set `cors_origin:` explicitly to opt in.
  @spec add_cors_headers(Plug.Conn.t()) :: Plug.Conn.t()
  def add_cors_headers(conn) do
    case conn.private[:cors_origin] do
      nil ->
        conn

      cors_origin ->
        conn
        |> put_resp_header("access-control-allow-origin", cors_origin)
        |> put_resp_header(
          "access-control-allow-methods",
          conn.private[:cors_methods] || @default_cors_methods
        )
        |> put_resp_header(
          "access-control-allow-headers",
          conn.private[:cors_headers] || @default_cors_headers
        )
        |> put_resp_header("access-control-expose-headers", @cors_expose_headers)
    end
  end

  @doc false
  # Runs a plug resolved at init/1, if one was configured.
  @spec run_plug(Plug.Conn.t(), atom()) :: Plug.Conn.t()
  def run_plug(conn, key) do
    case conn.private[key] do
      nil -> conn
      {mod, plug_opts} -> mod.call(conn, plug_opts)
    end
  end

  @doc false
  # A request answered before `:parse_body` (a 401, a 429, an Origin 403)
  # leaves its body unread, and on an HTTP/1.1 keep-alive connection Bandit
  # then reads that body to its end (up to 8 MB by default) before the next
  # request. Such a response closes the connection instead, so a rejected
  # request never costs a body read. Requests without a body keep theirs.
  @spec close_if_body_left_unread(Plug.Conn.t()) :: Plug.Conn.t()
  def close_if_body_left_unread(conn) do
    if body?(conn), do: register_before_send(conn, &close_unread/1), else: conn
  end

  defp body?(conn) do
    case get_req_header(conn, "content-length") do
      ["0"] -> false
      [] -> get_req_header(conn, "transfer-encoding") != []
      _length -> true
    end
  end

  defp close_unread(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn),
    do: put_resp_header(conn, "connection", "close")

  defp close_unread(conn), do: conn

  @doc false
  # The `:parse_body` plug: `Plug.Parsers` with the options built at
  # `init/1`. Raises `Plug.Parsers.RequestTooLargeError` (413) over
  # `:max_body_bytes` or `:max_parse_heap_size`, and
  # `Plug.Parsers.ParseError` (400) on invalid JSON.
  @spec parse_body(Plug.Conn.t()) :: Plug.Conn.t()
  def parse_body(conn), do: Plug.Parsers.call(conn, conn.private[:body_parsers])

  @metadata_path [".well-known", "oauth-protected-resource"]

  @doc false
  # RFC 9728 requires the protected-resource metadata document to be publicly
  # reachable: it is what a client fetches *after* a 401 to discover the
  # authorization server. Running the auth plug over it would make discovery
  # depend on already being authenticated.
  @spec authenticate(Plug.Conn.t()) :: Plug.Conn.t()
  def authenticate(%Plug.Conn{path_info: @metadata_path} = conn), do: conn
  def authenticate(conn), do: run_plug(conn, :auth_plug)

  # --- routes -----------------------------------------------------------

  @doc false
  @spec oauth_protected_resource(Plug.Conn.t()) :: Plug.Conn.t()
  def oauth_protected_resource(conn) do
    auth_config = conn.private[:auth_config]

    if is_list(auth_config) and auth_config != [] and
         Keyword.get(auth_config, :strategy) == :oauth do
      send_json(conn, 200, ConduitMcp.OAuth.ResourceMetadata.build(auth_config))
    else
      send_resp(conn, 404, "Not found")
    end
  end

  @doc false
  # The `:classify_era` plug, run on POST and DELETE after authentication and
  # before `:message_rate_limit`.
  #
  # `ConduitMcp.Plugs.HeaderValidation` classifies the body
  # (`ConduitMcp.Era.classify/2`). A modern request has its `ConduitMcp.Ctx`
  # stored and its `MCP-Protocol-Version` / `Mcp-*` headers validated; every
  # rejection is a 400 with a modern JSON-RPC error. A legacy request gets
  # check_legacy_version/1. Its context is built later, by the handler, once
  # `:validate_session` has resolved its session.
  @spec classify_era(Plug.Conn.t()) :: Plug.Conn.t()
  def classify_era(%Plug.Conn{method: method} = conn) when method in ["POST", "DELETE"] do
    conn = Plugs.HeaderValidation.call(conn, [])

    if conn.halted or modern?(conn), do: conn, else: check_legacy_version(conn)
  end

  def classify_era(conn), do: conn

  @doc false
  # Whether `:classify_era` classified this request as modern. The modern
  # path skips `:validate_session` and never mints a session.
  @spec modern?(Plug.Conn.t()) :: boolean()
  def modern?(conn), do: match?(%Ctx{era: :modern}, Ctx.from_conn(conn))

  # 2025-11-25 (and 2025-06-18) Streamable HTTP: a request whose
  # `MCP-Protocol-Version` names an invalid or unsupported version MUST get
  # 400 Bad Request; a request without the header is served as before (the
  # specification's default is 2025-03-26 when the server cannot tell the
  # version otherwise). `initialize` is exempt: the header is defined for the
  # requests *after* initialization, and a client probing with a newer header
  # must reach version negotiation, not a 400.
  defp check_legacy_version(conn) do
    case get_req_header(conn, "mcp-protocol-version") do
      [] ->
        conn

      [version] when is_binary(version) ->
        if version in Protocol.supported_versions() or initialize?(conn),
          do: conn,
          else: reject_legacy_version(conn)

      _several ->
        if initialize?(conn), do: conn, else: reject_legacy_version(conn)
    end
  end

  defp initialize?(%Plug.Conn{body_params: %{"method" => "initialize"}}), do: true
  defp initialize?(_conn), do: false

  # The rejected value is never echoed: it is client input.
  defp reject_legacy_version(conn) do
    id =
      case conn.body_params do
        %{"id" => id} when is_binary(id) or is_integer(id) -> id
        _ -> nil
      end

    conn
    |> send_json(
      400,
      Protocol.error_response(
        id,
        Protocol.invalid_request(),
        "Unsupported MCP-Protocol-Version header",
        %{"supported" => Protocol.supported_versions()}
      )
    )
    |> halt()
  end

  @doc """
  The shared JSON-RPC POST body dispatch.

  A notification or a JSON-RPC response is answered `202 Accepted` with no
  body. A request is answered with its JSON-RPC response and an
  `mcp-protocol-version` header (see `put_protocol_version_header/2`).

  A **legacy** request's response is sent at HTTP 200, except that under
  `strategy: :oauth` an insufficient-scope error is answered 403 with an
  `insufficient_scope` Bearer challenge (`ConduitMcp.Plugs.OAuth.forbidden/4`),
  so the client can step up.

  A **modern** request (one the `:classify_era` plug stored a modern
  `ConduitMcp.Ctx` for) is dispatched with `ConduitMcp.Handler.dispatch/3`.
  Its response is sent at `ConduitMcp.Protocol.Modern.http_status/1` (400
  for `-32020`/`-32021`/`-32022`, 404 for an unknown method, else 200), with
  the same 403 challenge. A `{:stream, spec}` dispatch of kind `:response` —
  a `tools/call` asking for progress or log notifications — is answered as a
  Server-Sent Events stream when the request's `Accept` includes
  `text/event-stream` (see `ConduitMcp.StreamSpec`), otherwise as plain JSON
  with its notifications dropped. One of kind `:listen` — a
  `subscriptions/listen` — is served by `ConduitMcp.Subscriptions` as a
  long-lived stream; without `text/event-stream` in `Accept` it is answered
  `406` with a `-32600` error, since it has no JSON form. `prepare` never
  runs for a modern request: the modern era has no sessions to mint.

  `prepare` runs after a successful legacy response map is produced and
  before it is sent, so a transport can attach transport-specific headers or
  state. It returns `{:ok, conn}` to continue, or `{:error, conn}` when it
  has already sent a response of its own.
  """
  @spec dispatch_post(Plug.Conn.t(), (Plug.Conn.t(), map() ->
                                        {:ok, Plug.Conn.t()} | {:error, Plug.Conn.t()})) ::
          Plug.Conn.t()
  def dispatch_post(conn, prepare \\ fn conn, _response -> {:ok, conn} end) do
    case conn.body_params do
      params when is_map(params) ->
        Logger.debug("Received request",
          method: Reflect.text(params["method"]),
          id: Reflect.text(params["id"], 64)
        )

        case Ctx.from_conn(conn) do
          %Ctx{era: :modern} = ctx ->
            dispatch_modern(conn, params, ctx)

          _legacy ->
            params
            |> Handler.handle_request(conn.private[:server_module], conn)
            |> send_reply(conn, prepare)
        end

      _ ->
        send_json(
          conn,
          400,
          Protocol.error_response(
            nil,
            Protocol.invalid_request(),
            "Request body must be valid JSON"
          )
        )
    end
  end

  defp dispatch_modern(conn, params, ctx) do
    case Handler.dispatch(params, conn.private[:server_module], ctx) do
      :noreply ->
        send_resp(conn, 202, "")

      {:reply, response} ->
        send_modern_reply(conn, response)

      {:stream, %StreamSpec{kind: :listen} = spec} ->
        if accepts_event_stream?(conn) do
          conn
          |> put_protocol_version_header(%{})
          |> Subscriptions.Stream.run(spec)
        else
          send_json(
            conn,
            406,
            Protocol.error_response(
              spec.request_id,
              Protocol.invalid_request(),
              "subscriptions/listen requires Accept: text/event-stream"
            )
          )
        end

      {:stream, spec} ->
        if accepts_event_stream?(conn) do
          conn
          |> put_protocol_version_header(%{})
          |> ResponseStream.run(spec, &send_modern_reply/2)
        else
          send_modern_reply(conn, StreamSpec.run(spec))
        end
    end
  end

  defp send_modern_reply(conn, response) do
    conn = put_protocol_version_header(conn, response)

    case insufficient_scope_challenge(conn, response) do
      {:sent, conn} -> conn
      :continue -> send_json(conn, Protocol.Modern.http_status(response), response)
    end
  end

  defp accepts_event_stream?(conn) do
    conn
    |> get_req_header("accept")
    |> Enum.any?(&String.contains?(&1, "text/event-stream"))
  end

  # A notification or a client's response: accepted, nothing to return.
  defp send_reply(:ok, conn, _prepare), do: send_resp(conn, 202, "")

  defp send_reply(response_map, conn, prepare) when is_map(response_map) do
    conn = put_protocol_version_header(conn, response_map)

    with :continue <- insufficient_scope_challenge(conn, response_map),
         {:ok, conn} <- prepare.(conn, response_map) do
      send_json(conn, 200, response_map)
    else
      {:sent, conn} -> conn
      {:error, conn} -> conn
    end
  end

  # Only OAuth answers insufficient scope at the HTTP layer: it is the one
  # strategy with an authorization server to step up with, and the Bearer
  # challenge is defined for its tokens. Every other strategy keeps the
  # JSON-RPC error at 200. The error is recognised by
  # `ConduitMcp.Handler.Common.insufficient_scope/1`, by code and `data`.
  #
  # `OptionalDeps.oauth_plug!/1` returns the module untyped: called on the
  # literal, a build without `:joken` (where this never runs) would warn
  # that `forbidden/4` is undefined.
  defp insufficient_scope_challenge(conn, response_map) do
    with {mod, plug_opts} <- oauth_plug(conn),
         {:ok, scopes} <- Common.insufficient_scope(response_map) do
      {:sent, OptionalDeps.oauth_plug!(mod).forbidden(conn, plug_opts, scopes, response_map)}
    else
      _ -> :continue
    end
  end

  defp oauth_plug(conn) do
    case conn.private[:auth_plug] do
      {ConduitMcp.Plugs.OAuth, _plug_opts} = plug -> plug
      _ -> nil
    end
  end

  @doc """
  Sets `mcp-protocol-version` on the response to request `response_map`.

  A modern request is answered with the version its `_meta` named (already
  validated by `ConduitMcp.Plugs.HeaderValidation`). Otherwise the value is
  the version this connection negotiated, most specific source first: an
  `initialize` result's own `protocolVersion`; then the version recorded on
  the request's session; then the request's `mcp-protocol-version` header;
  then `ConduitMcp.Protocol.protocol_version/0`. A session or header value is
  used only when it is in `ConduitMcp.Protocol.supported_versions/0`, so
  client input is never echoed unvalidated.
  """
  @spec put_protocol_version_header(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def put_protocol_version_header(conn, response_map) do
    version =
      case Ctx.from_conn(conn) do
        %Ctx{era: :modern, version: version} when is_binary(version) -> version
        _ -> negotiated_version(conn, response_map)
      end

    put_resp_header(conn, "mcp-protocol-version", version)
  end

  defp negotiated_version(
         %Plug.Conn{body_params: %{"method" => "initialize"}},
         %{"result" => %{"protocolVersion" => version}}
       )
       when is_binary(version),
       do: version

  defp negotiated_version(conn, _response_map) do
    session_version = get_in(conn.private, [:mcp_session_data, "protocol_version"])
    header_version = conn |> get_req_header("mcp-protocol-version") |> List.first()

    Enum.find(
      [session_version, header_version],
      Protocol.protocol_version(),
      &(&1 in Protocol.supported_versions())
    )
  end

  @doc false
  @spec send_json(Plug.Conn.t(), non_neg_integer(), term()) :: Plug.Conn.t()
  def send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
  end
end
