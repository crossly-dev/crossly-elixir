# A minimal Crossly webhook receiver on Plug + Cowboy, no Phoenix.
#
#   CROSSLY_WEBHOOK_SECRET=... elixir webhook_server.exs
#   # then point a webhook endpoint (Settings → Webhooks) at http://<host>:8080/webhooks/crossly
#
# Crossly.WebhookPlug reads and verifies the exact bytes received (no Plug.Parsers runs before it here) and answers
# 400 itself when they do not verify; the route below only ever sees verified events.

Mix.install([{:crossly, "~> 0.2"}, {:plug_cowboy, "~> 2.7"}, {:jason, "~> 1.4"}])

defmodule WebhookRouter do
  use Plug.Router

  plug Crossly.WebhookPlug, secret: {System, :fetch_env!, ["CROSSLY_WEBHOOK_SECRET"]}, path: "/webhooks/crossly"
  plug :match
  plug :dispatch

  post "/webhooks/crossly" do
    event = conn.assigns.crossly_event
    IO.puts("#{event["type"]}: #{inspect(event["data"])}")
    # Answer fast; do slow work after replying (a Task or a job queue), or Crossly retries the delivery.
    send_resp(conn, 204, "")
  end

  match _ do
    send_resp(conn, 404, "")
  end
end

{:ok, _} = Plug.Cowboy.http(WebhookRouter, [], port: 8080)
Process.sleep(:infinity)
