if Code.ensure_loaded?(PromEx) do
  defmodule ConduitMcp.PromExTest do
    use ExUnit.Case, async: true

    alias ConduitMcp.PromEx

    defmodule DeclaredServer do
      use ConduitMcp.Server

      tool "echo", "Echo" do
        param(:message, :string, "Message")
        handle(fn _conn, params -> text(params["message"] || "") end)
      end

      prompt "greet", "Greet" do
        arg(:name, :string, "Name")
        get(fn _conn, args -> [user("Hello #{args["name"]}")] end)
      end
    end

    # No validation schemas, so the plugin cannot ask it what it declares.
    defmodule ManualServer do
      use ConduitMcp.Server, dsl: false
    end

    defp metrics_for(event) do
      for group <- PromEx.event_metrics(otp_app: :test_app),
          metric <- group.metrics,
          metric.event_name == event,
          do: metric
    end

    defp distinct_labels(event, tag, metadata_for) do
      for metric <- metrics_for(event), n <- 1..1_000, uniq: true do
        metric.tag_values.(metadata_for.("zzq-junk-#{n}"))[tag]
      end
    end

    describe "event_metrics/1" do
      test "returns list of event metric groups" do
        opts = [otp_app: :test_app]
        metrics = PromEx.event_metrics(opts)

        assert is_list(metrics)
        assert length(metrics) == 12
      end

      # Tool names, rule ids and notification methods come from the server or
      # the operator, and client names may be per tenant: none may become a
      # label.
      test "client metrics are tagged with closed sets only" do
        group =
          Enum.find(
            PromEx.event_metrics(otp_app: :test_app),
            &(&1.group_name == :conduit_mcp_client_metrics)
          )

        closed =
          [:method, :status, :error_kind, :is_error, :to, :reason, :kind] ++
            [:target, :decision, :source, :approval, :api]

        for metric <- group.metrics do
          assert metric.tags -- closed == [], inspect(metric.name)
        end

        policy =
          Enum.find(
            group.metrics,
            &(&1.event_name == [:conduit_mcp, :client, :policy, :decision])
          )

        assert policy.tag_values.(%{
                 target: :tool,
                 tool_name: "x",
                 rule_id: "r",
                 principal: "u",
                 decision: :ask,
                 source: :ask,
                 reason: :ask_rule,
                 approval: :once
               }) == %{
                 target: "tool",
                 decision: "ask",
                 source: "ask",
                 reason: "ask_rule",
                 approval: "once"
               }

        fallback =
          Enum.find(
            group.metrics,
            &(&1.event_name == [:conduit_mcp, :client, :adapter, :strict_fallback])
          )

        assert fallback.tag_values.(%{
                 client: {MyApp.Hub, "tenant"},
                 provider: :openai,
                 api: :chat,
                 tool_name: "github__search",
                 reason: :max_depth
               }) == %{api: "chat", reason: "max_depth"}
      end

      # The plugin used to skip rate limiting, cancellation and the janitors,
      # so those events were invisible in Prometheus.
      test "every event in Telemetry.events/0 feeds a metric" do
        metered =
          [otp_app: :test_app]
          |> PromEx.event_metrics()
          |> Enum.flat_map(& &1.metrics)
          |> MapSet.new(& &1.event_name)

        assert MapSet.new(ConduitMcp.Telemetry.events()) == metered
      end

      test "subscription metrics are tagged with the stop reason or drop topic only" do
        group =
          [otp_app: :test_app]
          |> PromEx.event_metrics()
          |> Enum.find(&(&1.group_name == :conduit_mcp_subscription_metrics))

        assert Enum.map(group.metrics, & &1.tags) == [[], [:topic], [:reason], [:reason]]

        [drop] = Enum.filter(group.metrics, &(&1.tags == [:topic]))
        assert drop.tag_values.(%{topic: :resource}) == %{topic: :resource}

        for metric <- group.metrics, metric.tags == [:reason] do
          assert metric.tag_values.(%{reason: :idle_timeout, filters: [:tools_list_changed]}) ==
                   %{reason: :idle_timeout}
        end
      end

      test "cancellation and cleanup counts are tagged with low-cardinality values only" do
        groups = PromEx.event_metrics(otp_app: :test_app)

        for group <- groups,
            group.group_name in [:conduit_mcp_cancellation_metrics, :conduit_mcp_cleanup_metrics],
            metric <- group.metrics do
          # request ids, scopes and client-supplied reasons are unbounded
          assert metric.tags -- [:store] == [], inspect(metric.name)
        end
      end

      test "MRTR metrics are tagged by method only" do
        [group] =
          for group <- PromEx.event_metrics(otp_app: :test_app),
              group.group_name == :conduit_mcp_mrtr_metrics,
              do: group

        assert Enum.map(group.metrics, & &1.tags) == [[:method], [:method]]

        assert Enum.map(group.metrics, & &1.tag_values.(%{method: "tools/call", round: 3})) ==
                 [%{method: "tools/call"}, %{method: "tools/call"}]
      end

      test "requires otp_app option" do
        assert_raise KeyError, fn ->
          PromEx.event_metrics([])
        end
      end

      test "accepts duration_unit option" do
        opts = [otp_app: :test_app, duration_unit: :second]
        metrics = PromEx.event_metrics(opts)

        # Should not crash with custom duration unit
        assert is_list(metrics)
      end

      test "request metrics group contains counter and distribution" do
        opts = [otp_app: :test_app]
        [request_metrics | _] = PromEx.event_metrics(opts)

        assert request_metrics.group_name == :conduit_mcp_request_metrics
        assert length(request_metrics.metrics) == 2

        # Check counter
        counter = Enum.at(request_metrics.metrics, 0)
        assert counter.event_name == [:conduit_mcp, :request, :stop]
        assert :method in counter.tags
        assert :status in counter.tags

        # Check distribution
        distribution = Enum.at(request_metrics.metrics, 1)
        assert distribution.event_name == [:conduit_mcp, :request, :stop]
        # Measurement is converted to function when using unit conversion
        assert is_function(distribution.measurement, 1) or distribution.measurement == :duration
        assert :method in distribution.tags
        assert :status in distribution.tags
      end

      test "tool metrics group contains counter and distribution" do
        opts = [otp_app: :test_app]
        [_, tool_metrics | _] = PromEx.event_metrics(opts)

        assert tool_metrics.group_name == :conduit_mcp_tool_metrics
        assert length(tool_metrics.metrics) == 2

        counter = Enum.at(tool_metrics.metrics, 0)
        assert counter.event_name == [:conduit_mcp, :tool, :execute]
        assert :tool_name in counter.tags
        assert :status in counter.tags

        distribution = Enum.at(tool_metrics.metrics, 1)
        assert distribution.event_name == [:conduit_mcp, :tool, :execute]
        assert :tool_name in distribution.tags
      end

      test "resource metrics group contains counter and distribution" do
        opts = [otp_app: :test_app]
        [_, _, resource_metrics | _] = PromEx.event_metrics(opts)

        assert resource_metrics.group_name == :conduit_mcp_resource_metrics
        assert length(resource_metrics.metrics) == 2

        counter = Enum.at(resource_metrics.metrics, 0)
        assert counter.event_name == [:conduit_mcp, :resource, :read]
        assert :status in counter.tags

        distribution = Enum.at(resource_metrics.metrics, 1)
        assert distribution.event_name == [:conduit_mcp, :resource, :read]
        assert :status in distribution.tags
      end

      test "prompt metrics group contains counter and distribution" do
        opts = [otp_app: :test_app]
        [_, _, _, prompt_metrics | _] = PromEx.event_metrics(opts)

        assert prompt_metrics.group_name == :conduit_mcp_prompt_metrics
        assert length(prompt_metrics.metrics) == 2

        counter = Enum.at(prompt_metrics.metrics, 0)
        assert counter.event_name == [:conduit_mcp, :prompt, :get]
        assert :prompt_name in counter.tags
        assert :status in counter.tags

        distribution = Enum.at(prompt_metrics.metrics, 1)
        assert distribution.event_name == [:conduit_mcp, :prompt, :get]
        assert :prompt_name in distribution.tags
      end

      test "auth metrics group contains counter and distribution" do
        opts = [otp_app: :test_app]

        auth_metrics =
          Enum.find(PromEx.event_metrics(opts), &(&1.group_name == :conduit_mcp_auth_metrics))

        assert auth_metrics
        assert length(auth_metrics.metrics) == 2

        counter = Enum.at(auth_metrics.metrics, 0)
        assert counter.event_name == [:conduit_mcp, :auth, :verify]
        assert :strategy in counter.tags
        assert :status in counter.tags

        distribution = Enum.at(auth_metrics.metrics, 1)
        assert distribution.event_name == [:conduit_mcp, :auth, :verify]
        assert :strategy in distribution.tags
      end

      test "uses correct metric prefix from otp_app" do
        opts = [otp_app: :my_custom_app]
        [request_metrics | _] = PromEx.event_metrics(opts)

        counter = Enum.at(request_metrics.metrics, 0)
        # Metric name should start with app prefix
        assert List.first(counter.name) == :my_custom_app
      end

      test "all distributions have appropriate histogram buckets" do
        opts = [otp_app: :test_app]

        distributions =
          for event <- PromEx.event_metrics(opts),
              %Telemetry.Metrics.Distribution{} = metric <- event.metrics,
              do: metric

        assert distributions != []

        Enum.each(distributions, fn distribution ->
          assert is_list(distribution.reporter_options[:buckets])
          assert length(distribution.reporter_options[:buckets]) > 0
        end)
      end
    end

    describe "tag extraction" do
      # `tag_values` runs inside the telemetry handler. If it needs a key an
      # emission does not carry, it raises there and `:telemetry` detaches the
      # reporter. So every metric must be satisfied by the keys its event
      # always carries, as `ConduitMcp.Telemetry` documents them.
      test "every metric gets its tags from the keys its event always carries" do
        samples = %{
          method: "tools/call",
          tool_name: "echo",
          prompt_name: "greet",
          server_module: DeclaredServer,
          status: :ok
        }

        specs = Map.new(ConduitMcp.Telemetry.__event_specs__(), &{elem(&1, 0), elem(&1, 2)})

        for group <- PromEx.event_metrics(otp_app: :test_app), metric <- group.metrics do
          metadata = Map.new(Map.fetch!(specs, metric.event_name), &{&1, samples[&1] || :sample})
          tags = metric.tag_values.(metadata)

          assert metric.tags -- Map.keys(tags) == [], inspect(metric.name)
        end
      end

      test "a routed method is its own label and anything else is one label" do
        for event <- [
              [:conduit_mcp, :request, :stop],
              [:conduit_mcp, :message_rate_limit, :check]
            ],
            metric <- metrics_for(event) do
          assert metric.tag_values.(%{method: "tools/call", status: :ok}).method == "tools/call"
          assert metric.tag_values.(%{method: nil, status: :ok}).method == "unknown"
        end

        for event <- [
              [:conduit_mcp, :request, :stop],
              [:conduit_mcp, :message_rate_limit, :check]
            ] do
          assert distinct_labels(event, :method, &%{method: &1, status: :error}) == ["other"]
        end
      end

      test "a declared tool or prompt is its own label and an undeclared one is not" do
        for {event, key, declared} <- [
              {[:conduit_mcp, :tool, :execute], :tool_name, "echo"},
              {[:conduit_mcp, :prompt, :get], :prompt_name, "greet"}
            ] do
          metadata = &%{key => &1, server_module: DeclaredServer, status: :error}

          for metric <- metrics_for(event) do
            assert metric.tag_values.(metadata.(declared))[key] == declared
            assert metric.tag_values.(metadata.(nil))[key] == "unknown"
          end

          # The server's catch-all answers an undeclared name, and it may even
          # answer `:ok`; the name is the client's either way.
          assert distinct_labels(event, key, metadata) == ["other"]
          assert distinct_labels(event, key, &%{metadata.(&1) | status: :ok}) == ["other"]
        end
      end

      test "a server that declares nothing labels only the names it answered" do
        for {event, key} <- [
              {[:conduit_mcp, :tool, :execute], :tool_name},
              {[:conduit_mcp, :prompt, :get], :prompt_name}
            ] do
          metadata = &%{key => &1, server_module: ManualServer, status: :error}

          assert distinct_labels(event, key, metadata) == ["other"]

          for metric <- metrics_for(event) do
            assert metric.tag_values.(%{metadata.("lookup") | status: :ok})[key] == "lookup"
          end
        end
      end

      test "a string label is clamped in length" do
        [metric | _] = metrics_for([:conduit_mcp, :client, :request, :start])
        long = String.duplicate("m", 10_000)

        assert String.length(metric.tag_values.(%{method: long}).method) == 200
        assert metric.tag_values.(%{method: "tools/list"}).method == "tools/list"
      end
    end

    describe "conditional compilation" do
      test "module exists when PromEx is loaded" do
        # If this test runs, PromEx is loaded
        assert Code.ensure_loaded?(ConduitMcp.PromEx)
        assert function_exported?(ConduitMcp.PromEx, :event_metrics, 1)
      end
    end
  end
end

# There is deliberately no `else` branch. `:prom_ex` is an optional dependency
# of this project, so it is always fetched and compiled for this suite and
# `Code.ensure_loaded?(PromEx)` is always true here — an "absent PromEx"
# assertion in this file can never fail. That configuration is covered for
# real by the bare-consumer CI job (`.github/scripts/bare_consumer_check.sh`),
# which builds conduit_mcp inside a consumer that declares no optional deps.
