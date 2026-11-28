# Print every listing in your Crossly store, page by page.
#
#   CROSSLY_TOKEN=crossly_pat_... elixir list_listings.exs

Mix.install([{:crossly, "~> 0.2"}])

conn = Crossly.client(System.fetch_env!("CROSSLY_TOKEN"))

try do
  Crossly.stream(fn page, limit -> CrosslySellerAPI.Api.Listings.list_listings(conn, page: page, limit: limit) end)
  |> Enum.each(fn listing -> IO.puts("#{listing.id}  #{listing.status}  #{listing.title}") end)
rescue
  # e.code is stable (unauthorized, rate_limited, …); quote e.correlation_id to support.
  e in Crossly.Error ->
    IO.puts(:stderr, "#{e.status} #{e.code}: #{e.message} (correlation id #{e.correlation_id || "-"})")
    System.halt(1)
end
