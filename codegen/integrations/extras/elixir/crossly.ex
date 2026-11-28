# Crossly.Error first: Crossly below pattern-matches its struct, which must exist when that clause compiles.
defmodule Crossly.Error do
  @moduledoc """
  A failed Crossly call, from the API's error envelope `{ error: { code, message, details }, correlationId }`.

  Branch on `code` (stable across versions), never on the message; quote `correlation_id` to support.
  `status` is the HTTP status (0 when no response arrived; nil when the result did not come through
  `Crossly.client/2`'s adapter).
  """
  defexception [:status, :code, :message, :details, :correlation_id, :retry_after, :body, :reason]

  @type t :: %__MODULE__{
          status: non_neg_integer() | nil,
          code: String.t(),
          message: String.t(),
          details: any,
          correlation_id: String.t() | nil,
          retry_after: non_neg_integer() | nil,
          body: binary() | nil,
          reason: any
        }

  @doc false
  def from_model(%{error: err} = model, last) do
    err = err || %{}
    headers = (last && last[:headers]) || []
    status = last && last[:status]

    %__MODULE__{
      status: status,
      code: get(err, :code) || if(status, do: "http_#{status}", else: "unknown_error"),
      message: get(err, :message) || "Crossly API error",
      details: get(err, :details),
      correlation_id: Map.get(model, :correlationId) || Crossly.Adapter.header(headers, "x-correlation-id"),
      retry_after: Crossly.Adapter.retry_after_seconds(Crossly.Adapter.header(headers, "retry-after"))
    }
  end

  @doc false
  def from_env(%Tesla.Env{status: status, headers: headers, body: body}) do
    parsed =
      with true <- is_binary(body) and body != "",
           {:ok, %{} = map} <- Poison.decode(body) do
        map
      else
        _ -> %{}
      end

    err = if is_map(parsed["error"]), do: parsed["error"], else: %{}

    %__MODULE__{
      status: status,
      code: err["code"] || "http_#{status}",
      message: err["message"] || "HTTP #{status} from the Crossly API",
      details: err["details"],
      correlation_id: parsed["correlationId"] || Crossly.Adapter.header(headers, "x-correlation-id"),
      retry_after: Crossly.Adapter.retry_after_seconds(Crossly.Adapter.header(headers, "retry-after")),
      body: if(is_binary(body), do: body)
    }
  end

  @doc false
  def network(reason) do
    %__MODULE__{status: 0, code: "network_error", message: "No response from the Crossly API: #{inspect(reason)}", reason: reason}
  end

  defp get(%{} = m, k), do: Map.get(m, k) || Map.get(m, Atom.to_string(k))
  defp get(_, _), do: nil
end

defmodule Crossly do
  @moduledoc """
  The Crossly client: a Tesla connection for the generated API modules, plus the things every integration
  otherwise writes by hand.

      conn = Crossly.client(System.fetch_env!("CROSSLY_TOKEN"))          # crossly_pat_…

      {:ok, page} =
        CrosslySellerAPI.Api.Listings.list_listings(conn, page: 1, limit: 25) |> Crossly.unwrap()

      Crossly.stream(fn page, limit ->
        CrosslySellerAPI.Api.Listings.list_listings(conn, page: page, limit: limit)
      end)
      |> Enum.each(&IO.puts(&1.id))

  `client/2` gives every call retries with exponential backoff (429, 5xx, no response; `Retry-After` honoured),
  an `Idempotency-Key` on every POST and PATCH (resent on its retries), a timeout and the
  `crossly-elixir/<version>` User-Agent (see `Crossly.Adapter`). `unwrap/1` turns the generated results, where an
  API error arrives as `{:ok, %Model.Error{}}`, into `{:ok, value}` or `{:error, %Crossly.Error{}}`.

  The same connection works with the buyer client's modules (`CrosslyBuyerAPI.Api.*`) when you pass a buyer
  OAuth token (`crossly_oat_…`).

  Hand-written, shipped with the generated client (hex package `crossly`).
  """

  @adapter_keys [
    :retries,
    :backoff_base_ms,
    :max_backoff_ms,
    :max_retry_after_ms,
    :timeout_ms,
    :idempotency,
    :user_agent,
    :adapter,
    :sleep,
    :on_retry
  ]

  @doc """
  A Tesla client authenticated with `token`, for any generated `Crossly*API.Api.*` function.

  Options:

    * `:base_url` - default `https://crossly.net/api` (e.g. `https://sandbox.crossly.net/api`)
    * `:timeout_ms` - per attempt, default 30_000
    * `:retries` - default 3; 0 turns retries off
    * `:backoff_base_ms`, `:max_backoff_ms`, `:max_retry_after_ms` - default 500, 20_000, 120_000
    * `:idempotency` - default true: an `Idempotency-Key` on every POST and PATCH
    * `:headers` - extra headers on every request, e.g. `[{"x-storefront-id", store_id}]`
    * `:user_agent` - appended after `crossly-elixir/<version>`
    * `:adapter` - the Tesla adapter doing the HTTP, default `config :tesla, :adapter`, else `Tesla.Adapter.Httpc`
    * `:on_retry` - `fn attempt, delay_ms, result -> ... end`, for logging
  """
  @spec client(String.t(), keyword()) :: Tesla.Client.t()
  def client(token, opts \\ []) when is_binary(token) do
    if token == "", do: raise(ArgumentError, "a Crossly token is required (crossly_pat_… or crossly_oat_…)")

    base =
      case Keyword.get(opts, :base_url) do
        nil -> []
        url -> [{Tesla.Middleware.BaseUrl, String.trim_trailing(url, "/")}]
      end

    headers = [{"authorization", "Bearer " <> token} | Keyword.get(opts, :headers, [])]
    Tesla.client(base ++ [{Tesla.Middleware.Headers, headers}], {Crossly.Adapter, Keyword.take(opts, @adapter_keys)})
  end

  @doc """
  Normalise a generated function's result:

    * `{:ok, %Crossly*API.Model.Error{}}` (how the generated code returns a mapped 4xx/5xx) and
      `{:error, %Tesla.Env{}}` (an unmapped status) become `{:error, %Crossly.Error{}}`;
    * `{:error, reason}` (no response) becomes `{:error, %Crossly.Error{status: 0, code: "network_error"}}`;
    * anything else passes through.
  """
  @spec unwrap({:ok, any} | {:error, any}) :: {:ok, any} | {:error, Crossly.Error.t()}
  def unwrap({:ok, %{__struct__: mod, error: _} = model} = ok) do
    if error_model?(mod), do: {:error, Crossly.Error.from_model(model, Process.get({Crossly, :last_response}))}, else: ok
  end

  def unwrap({:ok, _} = ok), do: ok
  def unwrap({:error, %Crossly.Error{}} = err), do: err
  def unwrap({:error, %Tesla.Env{} = env}), do: {:error, Crossly.Error.from_env(env)}
  def unwrap({:error, reason}), do: {:error, Crossly.Error.network(reason)}

  @doc "Like `unwrap/1`, returning the value or raising `Crossly.Error`."
  def unwrap!(result) do
    case unwrap(result) do
      {:ok, value} -> value
      {:error, error} -> raise error
    end
  end

  @doc """
  Every row of a paged list, as a lazy stream. `fetch.(page, limit)` makes one generated call; paging stops at
  `pagination.totalPages`, or at a short or empty page. Raises `Crossly.Error` if a page fails.

  Options: `:limit` (default 100), `:start_page` (default 1).
  """
  @spec stream((pos_integer, pos_integer -> any), keyword()) :: Enumerable.t()
  def stream(fetch, opts \\ []) when is_function(fetch, 2) do
    limit = Keyword.get(opts, :limit, 100)

    Stream.resource(
      fn -> Keyword.get(opts, :start_page, 1) end,
      fn
        :done ->
          {:halt, :done}

        page ->
          response = unwrap!(fetch.(page, limit))
          rows = field(response, :data) || []
          pagination = field(response, :pagination)
          total = pagination && (field(pagination, :totalPages) || field(pagination, :pages))

          next =
            cond do
              rows == [] or pagination == nil -> :done
              total != nil -> if page >= total, do: :done, else: page + 1
              length(rows) < limit -> :done
              true -> page + 1
            end

          {rows, next}
      end,
      fn _ -> :ok end
    )
  end

  @doc """
  Run `fun` with `key` as the `Idempotency-Key` of the writes it makes (in this process): a key you can recompute
  (an order id, a job id) when the retry may come from a later process, not only from the client's own retries.
  """
  def idempotent(key, fun) when is_binary(key) and is_function(fun, 0) do
    previous = Process.get({Crossly, :idempotency_key})
    Process.put({Crossly, :idempotency_key}, key)

    try do
      fun.()
    after
      if previous, do: Process.put({Crossly, :idempotency_key}, previous), else: Process.delete({Crossly, :idempotency_key})
    end
  end

  defp error_model?(mod) do
    name = Atom.to_string(mod)
    String.starts_with?(name, "Elixir.Crossly") and String.ends_with?(name, ".Model.Error")
  end

  defp field(%{} = map, key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp field(_, _), do: nil
end
