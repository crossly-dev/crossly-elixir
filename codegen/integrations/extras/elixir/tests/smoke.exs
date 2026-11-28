# Exercise the hand-written layer against the generated client, with a fake Tesla adapter (no network).
#
#   mix run smoke.exs <seller|buyer>
#
# Run by codegen/ci/check-elixir.sh in a copy of the client the extras were vendored into (plus plug, for the
# webhook plug). Not shipped in the package.

defmodule Smoke.Fake do
  # The "real" adapter under Crossly.Adapter: pops a queued reply per request and records what was sent.
  def start(replies), do: Agent.start_link(fn -> %{queue: replies, seen: []} end)

  def call(env, agent) do
    reply =
      Agent.get_and_update(agent, fn %{queue: [r | rest], seen: seen} ->
        {r, %{queue: rest, seen: seen ++ [env]}}
      end)

    case reply do
      {:error, reason} ->
        {:error, reason}

      :hang ->
        Process.sleep(1_000)
        {:ok, %{env | status: 200, body: "{}"}}

      {status, headers, body} ->
        {:ok, %{env | status: status, headers: headers, body: body}}
    end
  end

  def seen(agent), do: Agent.get(agent, & &1.seen)
end

defmodule Smoke do
  def check(ok, what) do
    Process.put(:checks, (Process.get(:checks) || 0) + 1)

    unless ok do
      Process.put(:failures, (Process.get(:failures) || 0) + 1)
      IO.puts("  FAIL #{what}")
    end
  end

  def slept do
    receive do
      {:slept, ms} -> [ms | slept()]
    after
      0 -> []
    end
  end

  def header(env, name), do: for({k, v} <- env.headers, String.downcase(k) == name, do: v)
end

check = &Smoke.check/2

api = List.first(System.argv()) || "seller"
buyer? = api == "buyer"
token = if buyer?, do: "crossly_oat_test", else: "crossly_pat_test"
connection = if buyer?, do: CrosslyBuyerAPI.Connection, else: CrosslySellerAPI.Connection

list = fn conn, page, limit ->
  if buyer? do
    apply(CrosslyBuyerAPI.Api.Buyer, :list_buyer_orders, [conn, [page: page, limit: limit]])
  else
    apply(CrosslySellerAPI.Api.Listings, :list_listings, [conn, [page: page, limit: limit]])
  end
end

me = self()

client = fn replies, opts ->
  {:ok, agent} = Smoke.Fake.start(replies)

  conn =
    Crossly.client(
      token,
      [adapter: {Smoke.Fake, agent}, sleep: fn ms -> send(me, {:slept, ms}) end, backoff_base_ms: 100] ++ opts
    )

  {conn, agent}
end

json = [{"content-type", "application/json"}]

page = fn rows, n, total ->
  {200, json, Poison.encode!(%{data: rows, pagination: %{page: n, limit: 2, total: 3, totalPages: total}})}
end

# 1. retries: 429 with Retry-After, then 503, then a typed success; headers on each attempt.
{conn, agent} =
  client.(
    [
      {429, [{"retry-after", "2"} | json], ~s({"error":{"code":"rate_limited","message":"slow"}})},
      {503, json, ~s({"error":{"code":"unavailable","message":"busy"}})},
      page.([%{id: "a"}, %{id: "b"}], 1, 2)
    ],
    []
  )

{:ok, res} = list.(conn, 1, 2) |> Crossly.unwrap()
seen = Smoke.Fake.seen(agent)
slept = Smoke.slept()
check.(length(res.data) == 2, "retried through 429 and 503 to a typed { data } response")
check.(length(seen) == 3, "3 attempts (got #{length(seen)})")
check.(Enum.at(slept, 0) == 2000, "first wait honours Retry-After: 2 (got #{inspect(slept)})")
s1 = Enum.at(slept, 1)
check.(is_integer(s1) and s1 >= 100 and s1 <= 200, "second wait is exponential, 100..200 ms (got #{inspect(slept)})")
first = hd(seen)
check.(Smoke.header(first, "authorization") == ["Bearer " <> token], "Bearer token sent")
ua = Smoke.header(first, "user-agent")
check.(match?([_], ua) and String.match?(hd(ua), ~r{\Acrossly-elixir/\d+\.\d+\.\d+}), "one User-Agent crossly-elixir/<version> (got #{inspect(ua)})")
check.(String.starts_with?(first.url, "https://crossly.net/api/v1/"), "default base URL (got #{first.url})")
check.(Smoke.header(first, "idempotency-key") == [], "no Idempotency-Key on a GET")

# 2. a mapped error ({:ok, %Model.Error{}}) becomes Crossly.Error with status, code and correlation id.
{conn, agent} =
  client.(
    [{404, [{"x-correlation-id", "corr_h"} | json], ~s({"error":{"code":"not_found","message":"No such thing","details":{"id":"x"}},"correlationId":"corr_b"})}],
    []
  )

{:error, e} = list.(conn, 1, 2) |> Crossly.unwrap()
check.(e.status == 404, "error status 404 (got #{inspect(e.status)})")
check.(e.code == "not_found", "error code from the envelope (got #{inspect(e.code)})")
check.(e.correlation_id == "corr_b", "error correlation id from the envelope")
check.(e.details == %{"id" => "x"}, "error details (got #{inspect(e.details)})")
check.(Exception.message(e) == "No such thing", "error message")
check.(length(Smoke.Fake.seen(agent)) == 1, "a 404 is not retried")

# 3. an unmapped status ({:error, %Tesla.Env{}}) is a Crossly.Error too.
{conn, _} = client.([{409, json, ~s({"error":{"code":"conflict","message":"Changed"},"correlationId":"c9"})}], [])
{:error, e} = list.(conn, 1, 2) |> Crossly.unwrap()
check.(e.status == 409 and e.code == "conflict" and e.correlation_id == "c9", "unmapped 409 decoded (got #{inspect(e)})")

# 4. timeouts are retried; then network_error.
{conn, agent} = client.([:hang, :hang], timeout_ms: 50, retries: 1)
{:error, e} = list.(conn, 1, 2) |> Crossly.unwrap()
check.(e.status == 0 and e.code == "network_error", "timeout surfaces as network_error (got #{inspect(e.code)})")
check.(length(Smoke.Fake.seen(agent)) == 2, "a timeout is retried")
Smoke.slept()

# 5. retries give up after :retries.
{conn, agent} = client.(List.duplicate({500, json, ~s({"error":{"code":"internal","message":"boom"},"correlationId":"c5"})}, 4), retries: 3)
{:error, e} = list.(conn, 1, 2) |> Crossly.unwrap()
check.(e.status == 500 and e.code == "internal" and e.correlation_id == "c5", "last 500 surfaces as Crossly.Error")
check.(length(Smoke.Fake.seen(agent)) == 4, "1 attempt + 3 retries")
Smoke.slept()

# 6. writes: one Idempotency-Key per call, reused by its retries; idempotent/2 chooses it.
{conn, agent} = client.([{502, [], ""}, {200, json, "{}"}, {200, json, "{}"}, {200, json, "{}"}], [])
connection.request(conn, method: :post, url: "/v1/anything", body: %{a: 1})
connection.request(conn, method: :patch, url: "/v1/anything", body: %{})
Crossly.idempotent("order-42-refund", fn -> connection.request(conn, method: :post, url: "/v1/anything", body: %{}) end)
[w0, w1, w2, w3] = Smoke.Fake.seen(agent)
[k0] = Smoke.header(w0, "idempotency-key")
check.(k0 =~ ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/, "POST carries a v4 UUID Idempotency-Key (got #{k0})")
check.(Smoke.header(w1, "idempotency-key") == [k0], "the retry reuses the same key")
check.(w1.body == w0.body and is_binary(w1.body), "the retry resends the encoded body")
check.(Smoke.header(w2, "idempotency-key") not in [[], [k0]], "a new call gets a new key")
check.(Smoke.header(w3, "idempotency-key") == ["order-42-refund"], "idempotent/2 sets the key")
Smoke.slept()

# 7. pagination.
{conn, agent} = client.([page.([%{id: "a"}, %{id: "b"}], 1, 2), page.([%{id: "c"}], 2, 2)], [])
ids = Crossly.stream(fn p, l -> list.(conn, p, l) end, limit: 2) |> Enum.map(& &1.id)
check.(ids == ["a", "b", "c"], "stream yields every row across pages (got #{inspect(ids)})")
check.(length(Smoke.Fake.seen(agent)) == 2, "stream stops at totalPages")

rows =
  Crossly.stream(fn p, l -> {:ok, %{data: if(p == 1, do: [1, 2], else: [3]), pagination: %{page: p, limit: l}}} end, limit: 2)
  |> Enum.to_list()

check.(rows == [1, 2, 3], "stream without totalPages stops on a short page")

# 8. the webhook plug.
secret = "whsec_smoke"
body = ~s({"id":"evt_1","type":"listing.sold","created":"2026-01-01T00:00:00.000Z","data":{"listingId":"lst_1"}})
t = System.system_time(:second)
sig = fn s -> "t=#{t},v1=" <> (:crypto.mac(:hmac, :sha256, s, "#{t}.#{body}") |> Base.encode16(case: :lower)) end
good = sig.(secret)
bad = sig.("not_the_secret")
req = fn signature, path -> Plug.Test.conn(:post, path, body) |> Plug.Conn.put_req_header("crossly-signature", signature) end
plug = Crossly.WebhookPlug.init(secret: secret)

ok = Crossly.WebhookPlug.call(req.(good, "/webhooks/crossly"), plug)
check.(!ok.halted and ok.assigns.crossly_event["type"] == "listing.sold" and ok.assigns.crossly_raw_body == body, "Plug: verified request carries the event")
no = Crossly.WebhookPlug.call(req.(bad, "/webhooks/crossly"), plug)
err = Poison.decode!(no.resp_body)
check.(no.halted and no.status == 400 and err["error"]["code"] == "bad_signature", "Plug: bad signature gets 400 bad_signature")
other = Crossly.WebhookPlug.call(req.(bad, "/elsewhere"), Crossly.WebhookPlug.init(secret: secret, path: "/webhooks/crossly"))
check.(!other.halted and other.status == nil, "Plug: other paths pass through")
System.delete_env("CROSSLY_WEBHOOK_SECRET")
missing = Crossly.WebhookPlug.call(req.(good, "/webhooks/crossly"), Crossly.WebhookPlug.init([]))
check.(missing.halted and missing.status == 500, "Plug: no secret configured is a 500")
{:ok, _, cached} = Crossly.WebhookPlug.CachingBodyReader.read_body(req.(good, "/webhooks/crossly"), [])
after_parsers = Crossly.WebhookPlug.call(cached, Crossly.WebhookPlug.init(secret: fn -> secret end))
check.(!after_parsers.halted and after_parsers.assigns.crossly_event["id"] == "evt_1", "Plug: verifies the body the caching reader kept")

checks = Process.get(:checks) || 0
failures = Process.get(:failures) || 0
IO.puts("  elixir extras (#{api}): #{checks - failures}/#{checks} checks pass")
if failures > 0, do: System.halt(1)
