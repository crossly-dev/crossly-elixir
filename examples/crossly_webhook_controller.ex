# Receiving Crossly webhooks in Phoenix.
#
# endpoint.ex: keep the raw body for the signature check (Plug.Parsers consumes it)
#
#     plug Plug.Parsers,
#       parsers: [:urlencoded, :multipart, :json],
#       pass: ["*/*"],
#       json_decoder: Phoenix.json_library(),
#       body_reader: {Crossly.WebhookPlug.CachingBodyReader, :read_body, []}
#
# router.ex
#
#     pipeline :crossly_webhooks do
#       plug Crossly.WebhookPlug, secret: {System, :fetch_env!, ["CROSSLY_WEBHOOK_SECRET"]}
#     end
#
#     scope "/webhooks", MyAppWeb do
#       pipe_through :crossly_webhooks
#       post "/crossly", CrosslyWebhookController, :create
#     end

defmodule MyAppWeb.CrosslyWebhookController do
  use MyAppWeb, :controller
  require Logger

  # Only verified requests get here: Crossly.WebhookPlug halted the others with a 400.
  def create(conn, _params) do
    case conn.assigns.crossly_event do
      %{"type" => "listing.sold", "data" => data} -> Logger.info("sold: #{inspect(data)}")
      %{"type" => type} -> Logger.debug("ignored #{type}")
    end

    # Answer fast; do slow work in a Task or a job queue, or Crossly retries the delivery.
    send_resp(conn, 204, "")
  end
end
