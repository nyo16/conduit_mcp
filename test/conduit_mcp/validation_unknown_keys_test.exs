defmodule ConduitMcp.ValidationUnknownKeysTest do
  # Undeclared argument keys are client-controlled in number and size, so the
  # cost of rejecting them and the size of the rejection must not grow with
  # them. Key normalisation used to convert each key with
  # `String.to_existing_atom/1` and a `rescue` inside `Map.new/2`, which is
  # quadratic in the number of misses: one 891 KB `tools/call` cost 13 s of CPU
  # and came back as a 6 MB error.
  use ExUnit.Case, async: true

  alias ConduitMcp.Handler
  alias ConduitMcp.Validation

  defmodule Server do
    use ConduitMcp.Server

    tool "echo", "Echo a message" do
      param(:message, :string, "Message", required: true)

      param :bag, :object, "Bag" do
        field(:name, :string, "Name")
      end

      handle(fn _conn, params -> text(params["message"]) end)
    end

    prompt "greet", "Greet someone" do
      arg(:name, :string, "Name", required: true)

      get(fn _conn, args -> [user("Hello #{args["name"]}")] end)
    end
  end

  # No name here is an existing atom, so each one is a miss.
  defp unknown_keys(count, value \\ 1) do
    Map.new(1..count, fn i -> {"zzq_unknown_#{i}_of_#{count}", value} end)
  end

  defp within(timeout, fun) do
    task = Task.async(fun)
    Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill)
  end

  describe "cost" do
    # 50 000 misses took about 5 s; a linear pass takes milliseconds. The
    # 1 000 ms budget is what the test exercises.
    test "a tool call with 50 000 unknown keys is rejected in linear time" do
      params = Map.put(unknown_keys(50_000), "message", "hi")

      assert {:ok, {:error, errors}} =
               within(1_000, fn -> Validation.validate_tool_params(Server, "echo", params) end)

      assert is_list(errors)
    end

    test "a prompt get with 50 000 unknown arguments is rejected in linear time" do
      args = Map.put(unknown_keys(50_000), "name", "Ada")

      assert {:ok, {:error, errors}} =
               within(1_000, fn -> Validation.validate_prompt_args(Server, "greet", args) end)

      assert is_list(errors)
    end

    test "a nested object with 50 000 unknown fields is rejected in linear time" do
      params = %{"message" => "hi", "bag" => unknown_keys(50_000)}

      assert {:ok, {:error, errors}} =
               within(1_000, fn -> Validation.validate_tool_params(Server, "echo", params) end)

      assert is_list(errors)
    end
  end

  describe "the rejection" do
    test "names at most 20 unknown parameters and counts the rest" do
      params = Map.put(unknown_keys(10_000), "message", "hi")

      assert {:error, errors} = Validation.validate_tool_params(Server, "echo", params)
      assert length(errors) == 21

      {named, [rest]} = Enum.split(errors, 20)

      for error <- named do
        assert Map.has_key?(params, error["parameter"])
        assert error["message"] == ~s(unknown parameter "#{error["parameter"]}")
      end

      assert rest == %{
               "parameter" => nil,
               "value" => nil,
               "message" => "9980 more unknown parameters"
             }
    end

    test "names every unknown parameter when there are 20 or fewer" do
      params = Map.put(unknown_keys(20), "message", "hi")

      assert {:error, errors} = Validation.validate_tool_params(Server, "echo", params)
      assert length(errors) == 20
      assert Enum.all?(errors, &(&1["message"] =~ "unknown parameter"))
    end

    test "counts the unknown fields of a nested object against its own path" do
      params = %{"message" => "hi", "bag" => unknown_keys(25)}

      assert {:error, errors} = Validation.validate_tool_params(Server, "echo", params)
      assert length(errors) == 21

      assert List.last(errors) == %{
               "parameter" => "bag",
               "value" => nil,
               "message" => ~s(5 more unknown fields in object "bag")
             }
    end

    test "does not echo the values of unknown parameters" do
      secret = String.duplicate("s3cr3t-", 1_000)
      params = Map.put(unknown_keys(3, secret), "message", "hi")

      assert {:error, errors} = Validation.validate_tool_params(Server, "echo", params)
      assert Enum.all?(errors, &is_nil(&1["value"]))
      refute JSON.encode!(errors) =~ "s3cr3t"
    end

    test "a tools/call with 10 000 unknown keys gets a small error response" do
      request = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{
          "name" => "echo",
          "arguments" => Map.put(unknown_keys(10_000, "payload"), "message", "hi")
        }
      }

      response = Handler.handle_request(request, Server)

      assert %{"error" => %{"message" => "Parameter validation failed", "data" => data}} =
               response

      assert length(data["errors"]) == 21
      assert byte_size(JSON.encode!(response)) < 4_000
    end
  end
end
