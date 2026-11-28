defmodule Crossly.WebhookPlug do
  @moduledoc """
  A Plug (Phoenix, or any Plug pipeline) that verifies the `Crossly-Signature` of an incoming webhook over the raw
  body. A request that does not verify gets a 400 `{"error": {"code", "message"}}` and is halted (500 when no secret
  is configured: that is the receiver's bug); a verified one carries `conn.assigns.crossly_event` (the decoded
  JSON: `"id"`, `"type"`, `"created"`, `"data"`) and `conn.assigns.crossly_raw_body`.

  `Plug.Parsers` consumes the body, and the signature is over the exact bytes received, so in Phoenix keep a copy
  with the body reader below, in `endpoint.ex`:

      plug Plug.Parsers,
        parsers: [:urlencoded, :multipart, :json],
        pass: ["*/*"],
        json_decoder: Phoenix.json_library(),
        body_reader: {Crossly.WebhookPlug.CachingBodyReader, :read_body, []}

  then in the router:

      pipeline :crossly_webhooks do
        plug Crossly.WebhookPlug, secret: {System, :fetch_env!, ["CROSSLY_WEBHOOK_SECRET"]}
      end

      scope "/webhooks" do
        pipe_through :crossly_webhooks
        post "/crossly", MyAppWeb.CrosslyWebhookController, :create
      end

  Placed before `Plug.Parsers` instead (with `path:`), it reads the body itself.

  Options:

    * `:secret` - a string, a `{module, function, args}` or a 0-arity function, read per request; default the
      `CROSSLY_WEBHOOK_SECRET` environment variable
    * `:path` - only verify this request path (exact string); default every request that reaches the plug
    * `:tolerance_seconds` - default 300
    * `:json` - the JSON library for the event, default Jason when present, else Poison

  Needs `plug`, which every Phoenix app has; the `crossly` package does not depend on it.
  Hand-written, shipped with the generated client (hex package `crossly`).
  """
  @compile {:no_warn_undefined, [Plug.Conn, Jason]}

  def init(opts), do: opts

  def call(conn, opts) do
    if opts[:path] && conn.request_path != opts[:path] do
      conn
    else
      verify(conn, opts)
    end
  end

  defp verify(conn, opts) do
    {raw, conn} = raw_body(conn)
    secret = secret(opts[:secret]) || System.get_env("CROSSLY_WEBHOOK_SECRET") || ""
    signature = conn |> Plug.Conn.get_req_header("crossly-signature") |> List.first()
    tolerance = Keyword.get(opts, :tolerance_seconds, 300)

    case CrosslyWebhooks.verify(raw, signature, secret, tolerance_seconds: tolerance) do
      {:ok, body} ->
        conn
        |> Plug.Conn.assign(:crossly_raw_body, body)
        |> Plug.Conn.assign(:crossly_event, decode(body, opts))

      {:error, %{reason: reason, message: message}} ->
        status = if reason == :missing_secret, do: 500, else: 400
        json = json_library(opts)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, json.encode!(%{error: %{code: Atom.to_string(reason), message: message}}))
        |> Plug.Conn.halt()
    end
  end

  defp raw_body(conn) do
    case conn.assigns[:raw_body] do
      nil -> read_all(conn, [])
      chunks when is_list(chunks) -> {chunks |> Enum.reverse() |> IO.iodata_to_binary(), conn}
      raw when is_binary(raw) -> {raw, conn}
    end
  end

  defp read_all(conn, acc) do
    case Plug.Conn.read_body(conn) do
      {:ok, chunk, conn} -> {IO.iodata_to_binary(Enum.reverse([chunk | acc])), conn}
      {:more, chunk, conn} -> read_all(conn, [chunk | acc])
      {:error, _} -> {IO.iodata_to_binary(Enum.reverse(acc)), conn}
    end
  end

  defp secret(nil), do: nil
  defp secret(s) when is_binary(s), do: s
  defp secret({m, f, a}), do: apply(m, f, a)
  defp secret(f) when is_function(f, 0), do: f.()

  defp decode(body, opts) do
    json_library(opts).decode!(body)
  rescue
    # The signature verified, so this is Crossly's JSON; an unparseable body still reaches the controller as
    # conn.assigns.crossly_raw_body.
    _ -> nil
  end

  defp json_library(opts) do
    opts[:json] || if(Code.ensure_loaded?(Jason), do: Jason, else: Poison)
  end
end

defmodule Crossly.WebhookPlug.CachingBodyReader do
  @moduledoc """
  A `Plug.Parsers` `:body_reader` that keeps the raw body in `conn.assigns.raw_body` (as a list of chunks, newest
  first), so `Crossly.WebhookPlug` can verify the exact bytes after the parsers ran.
  """
  @compile {:no_warn_undefined, [Plug.Conn]}

  def read_body(conn, opts) do
    case Plug.Conn.read_body(conn, opts) do
      {:ok, body, conn} -> {:ok, body, keep(conn, body)}
      {:more, body, conn} -> {:more, body, keep(conn, body)}
      other -> other
    end
  end

  defp keep(conn, chunk) do
    Plug.Conn.assign(conn, :raw_body, [chunk | (conn.assigns[:raw_body] || [])])
  end
end
