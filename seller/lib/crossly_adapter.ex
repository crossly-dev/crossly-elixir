defmodule Crossly.Adapter do
  @moduledoc """
  A Tesla adapter that wraps the real one (`Tesla.Adapter.Httpc` unless `config :tesla, :adapter` names another)
  and adds, below every middleware the generated connection plugs:

    * retries on 429, 500, 502, 503, 504 and on no response at all, with exponential backoff, honouring
      `Retry-After`;
    * an `Idempotency-Key` on every POST and PATCH, chosen once per call and resent on each of its retries, so the
      API replays a retried write instead of applying it twice (`Crossly.idempotent/2` chooses it);
    * a per-attempt timeout;
    * `User-Agent: crossly-elixir/<version>` (replacing the generated `Elixir`).

  It is an adapter rather than a middleware because the generated `Connection` plugs its own headers after the
  client's middleware; the adapter runs last, on the request as it is sent. `Crossly.client/2` sets it up.

  Hand-written, shipped with the generated client (hex package `crossly`).
  """

  @retry_statuses [429, 500, 502, 503, 504]
  @defaults [
    retries: 3,
    backoff_base_ms: 500,
    max_backoff_ms: 20_000,
    max_retry_after_ms: 120_000,
    timeout_ms: 30_000,
    idempotency: true
  ]

  @doc false
  def call(%Tesla.Env{} = env, opts) do
    opts = Keyword.merge(@defaults, opts || [])
    Process.delete({Crossly, :last_response})
    {inner, inner_opts} = inner_adapter(Keyword.get(opts, :adapter))

    env =
      env
      |> put_header("user-agent", user_agent(opts))
      |> maybe_put_idempotency_key(opts)

    result = attempt(env, inner, inner_opts, opts, 0)

    case result do
      {:ok, %Tesla.Env{status: status, headers: headers}} ->
        Process.put({Crossly, :last_response}, %{status: status, headers: headers})

      _ ->
        :ok
    end

    result
  end

  defp attempt(env, inner, inner_opts, opts, retries) do
    result = run(env, inner, inner_opts, opts[:timeout_ms])

    if retries < opts[:retries] and retryable?(result) do
      delay = delay_ms(retries + 1, result, opts)
      if f = opts[:on_retry], do: f.(retries + 1, delay, result)
      (opts[:sleep] || (&Process.sleep/1)).(delay)
      attempt(env, inner, inner_opts, opts, retries + 1)
    else
      result
    end
  end

  # One attempt, bounded by the timeout. A crash inside the adapter comes back as {:error, {:exception, e}}
  # instead of taking the caller down with it (and is not retried: it is a bug, not a transient failure).
  defp run(env, inner, inner_opts, timeout) do
    task =
      Task.async(fn ->
        try do
          inner.call(env, inner_opts)
        rescue
          e -> {:error, {:exception, e}}
        catch
          kind, reason -> {:error, {kind, reason}}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, :timeout}
      {:exit, reason} -> {:error, {:exit, reason}}
    end
  end

  defp retryable?({:ok, %Tesla.Env{status: status}}), do: status in @retry_statuses
  defp retryable?({:error, {:exception, _}}), do: false
  defp retryable?({:error, _}), do: true
  defp retryable?(_), do: false

  @doc false
  # Retry-After when sent (capped), else backoff_base * 2^(n-1), capped, jittered into its upper half.
  def delay_ms(retry, result, opts) do
    after_s =
      case result do
        {:ok, %Tesla.Env{headers: headers}} -> retry_after_seconds(header(headers, "retry-after"))
        _ -> nil
      end

    if after_s do
      min(after_s * 1000, opts[:max_retry_after_ms])
    else
      ceiling = min(opts[:max_backoff_ms], opts[:backoff_base_ms] * Integer.pow(2, retry - 1))
      half = div(ceiling, 2)
      half + :rand.uniform(max(ceiling - half, 1)) - 1
    end
  end

  @doc false
  def retry_after_seconds(nil), do: nil

  def retry_after_seconds(value) do
    value = String.trim(value)

    cond do
      value =~ ~r/\A[0-9]+\z/ ->
        String.to_integer(value)

      Code.ensure_loaded?(:httpd_util) ->
        # apply/3: :inets may be absent from a release, and is not a declared dependency.
        case apply(:httpd_util, :convert_request_date, [String.to_charlist(value)]) do
          :bad_date ->
            nil

          datetime ->
            at = :calendar.datetime_to_gregorian_seconds(datetime) - 62_167_219_200
            max(at - System.system_time(:second), 0)
        end

      true ->
        nil
    end
  end

  @doc false
  def header(headers, name) do
    Enum.find_value(headers || [], fn {k, v} -> if String.downcase(to_string(k)) == name, do: v end)
  end

  defp put_header(env, name, value) do
    headers = Enum.reject(env.headers, fn {k, _} -> String.downcase(to_string(k)) == name end)
    %{env | headers: headers ++ [{name, value}]}
  end

  defp maybe_put_idempotency_key(%Tesla.Env{method: method} = env, opts) do
    if opts[:idempotency] and method in [:post, :patch] and header(env.headers, "idempotency-key") == nil do
      put_header(env, "idempotency-key", Process.get({Crossly, :idempotency_key}) || uuid4())
    else
      env
    end
  end

  defp user_agent(opts) do
    vsn =
      case Application.spec(:crossly, :vsn) || Application.spec(:crossly_buyer, :vsn) do
        nil -> "0.0.0"
        v -> to_string(v)
      end

    Enum.join(Enum.reject(["crossly-elixir/" <> vsn, opts[:user_agent]], &is_nil/1), " ")
  end

  defp inner_adapter(nil), do: inner_adapter(Application.get_env(:tesla, :adapter, Tesla.Adapter.Httpc))
  defp inner_adapter({mod, opts}) when is_atom(mod), do: {mod, opts}
  defp inner_adapter(mod) when is_atom(mod), do: {mod, []}

  defp uuid4 do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<u0::32, u1::16, u2::16, u3::16, u4::48>> = <<a::48, 4::4, b::12, 2::2, c::62>>

    [u0, u1, u2, u3, u4]
    |> Enum.zip([8, 4, 4, 4, 12])
    |> Enum.map(fn {n, w} -> n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(w, "0") end)
    |> Enum.join("-")
  end
end
