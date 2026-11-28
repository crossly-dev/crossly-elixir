# Run the shared vectors against the Elixir port:  elixir check_vectors.exs
# Exit 1 on any mismatch, including a vector that must fail and did not.
#
# Reads test-vectors.tsv (bodies base64) rather than the JSON twin: Elixir has
# no JSON in its standard library before 1.18, and the port has no dependencies.

Code.require_file("crossly_webhooks.ex", __DIR__)

tolerance = 300

vectors =
  Path.join([__DIR__, "..", "test-vectors.tsv"])
  |> File.read!()
  |> String.split("\n")
  |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
  |> Enum.map(fn line ->
    [name, body64, header, secret, now, expect] = String.split(String.trim_trailing(line, "\r"), "\t")
    %{
      name: name,
      body: Base.decode64!(body64),
      header: header,
      secret: secret,
      now: String.to_integer(now),
      expect: expect
    }
  end)

results =
  Enum.map(vectors, fn v ->
    got =
      try do
        case CrosslyWebhooks.verify(v.body, v.header, v.secret, tolerance_seconds: tolerance, now: v.now) do
          {:ok, body} when body == v.body -> "ok"
          {:ok, _other} -> "ok_but_wrong_body"
          # a map pattern: the struct is defined by require_file at run time, after this file compiled
          {:error, %{__struct__: CrosslyWebhooks.VerificationError, reason: reason}} -> Atom.to_string(reason)
        end
      rescue
        # Any raise is itself a failure: a verifier must reject cleanly, never crash.
        e -> "threw:#{inspect(e.__struct__)}"
      end

    if got == v.expect do
      :ok
    else
      IO.puts("  MISMATCH #{v.name}: expected #{v.expect}, got #{got}")
      :mismatch
    end
  end)

ok = Enum.count(results, &(&1 == :ok))
failing = Enum.count(vectors, &(&1.expect != "ok"))
IO.puts("  elixir: #{ok}/#{length(vectors)} vectors agree (#{failing} must fail verification)")
if ok != length(vectors) or vectors == [], do: System.halt(1)
