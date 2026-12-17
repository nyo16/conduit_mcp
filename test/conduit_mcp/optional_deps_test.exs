defmodule ConduitMcp.OptionalDepsTest do
  use ExUnit.Case, async: true

  alias ConduitMcp.OptionalDependencyError
  alias ConduitMcp.OptionalDeps

  defmodule NotAKeyProvider do
    @moduledoc false
    def unrelated, do: :ok
  end

  defmodule HalfKeyProvider do
    @moduledoc false
    # `fetch_keys/1` only. This is the shape that used to pass `init/1` and
    # then raise UndefinedFunctionError on the first `kid`-bearing token.
    def fetch_keys(_config), do: {:ok, []}
  end

  describe "validate_key_provider!/1" do
    test "rejects a module that does not export fetch_keys/1" do
      assert_raise ArgumentError, ~r/does not export fetch_keys\/1/, fn ->
        OptionalDeps.validate_key_provider!(NotAKeyProvider)
      end
    end

    test "rejects a module that exports fetch_keys/1 but not fetch_key/2" do
      # `fetch_signing_key/2` dispatches on the token's `kid` header, so
      # `fetch_key/2` is the branch every token from a real JWKS-publishing
      # authorization server takes. Validating only `fetch_keys/1` moved
      # nothing to boot time for the common case.
      assert_raise ArgumentError, ~r/does not export fetch_key\/2/, fn ->
        OptionalDeps.validate_key_provider!(HalfKeyProvider)
      end
    end

    test "accepts the built-in providers, which implement both callbacks" do
      assert :ok = OptionalDeps.validate_key_provider!(ConduitMcp.OAuth.KeyProvider.Static)
      assert :ok = OptionalDeps.validate_key_provider!(ConduitMcp.OAuth.KeyProvider.JWKS)
    end

    test "rejects a module that cannot be loaded" do
      assert_raise ArgumentError, ~r/could not be loaded/, fn ->
        OptionalDeps.validate_key_provider!(ConduitMcp.NoSuchKeyProvider)
      end
    end
  end

  describe "OptionalDependencyError" do
    test "names both the dependency and the rebuild command" do
      error =
        OptionalDependencyError.exception(
          feature: "The :oauth auth strategy",
          module: ConduitMcp.Plugs.OAuth,
          deps: [{:joken, "~> 2.6"}, {:jose, "~> 1.11"}]
        )

      message = Exception.message(error)

      assert message =~ "The :oauth auth strategy"
      assert message =~ "ConduitMcp.Plugs.OAuth"
      assert message =~ ~s({:joken, "~> 2.6"})
      assert message =~ ~s({:jose, "~> 1.11"})
      assert message =~ "mix deps.compile conduit_mcp --force"
    end

    test "uses singular phrasing for a single dependency" do
      message =
        OptionalDependencyError.exception(
          feature: "The JWKS key provider",
          module: ConduitMcp.OAuth.KeyProvider.JWKS,
          deps: [{:req, "~> 0.6.1 or ~> 0.7"}]
        )
        |> Exception.message()

      assert message =~ ":req is available"
    end
  end

  describe "finch!/0" do
    test "returns the client's HTTP module when Finch is compiled in" do
      assert OptionalDeps.finch!() == ConduitMcp.Client.HTTP
    end

    test "raises naming :finch and the version floor when the module is absent" do
      error =
        assert_raise OptionalDependencyError, fn ->
          OptionalDeps.finch!(ConduitMcp.Client.NoSuchHTTP)
        end

      assert error.deps == [{:finch, "~> 0.22"}]
      assert Exception.message(error) =~ ~s({:finch, "~> 0.22"})
      assert Exception.message(error) =~ "Streamable HTTP client transport"
    end
  end

  describe "oauth_plug!/0, oauth_client!/0, client_assertion!/0" do
    test "return their modules when the deps are compiled in" do
      assert OptionalDeps.oauth_plug!() == ConduitMcp.Plugs.OAuth
      assert OptionalDeps.oauth_client!() == ConduitMcp.Client.OAuth.Session
      assert OptionalDeps.client_assertion!() == ConduitMcp.Client.OAuth.ClientAssertion
    end

    test "raise naming the missing dependency when the module is absent" do
      for {check, deps} <- [
            {&OptionalDeps.oauth_plug!/1,
             [{:joken, "~> 2.6"}, {:jose, "~> 1.11 and >= 1.11.13"}]},
            {&OptionalDeps.oauth_client!/1, [{:finch, "~> 0.22"}]},
            {&OptionalDeps.client_assertion!/1, [{:jose, "~> 1.11 and >= 1.11.13"}]}
          ] do
        error = assert_raise OptionalDependencyError, fn -> check.(ConduitMcp.NoSuchModule) end
        assert error.deps == deps
        assert Exception.message(error) =~ "mix deps.compile conduit_mcp --force"
      end
    end
  end

  describe "availability in this build" do
    test "optional deps are present for the library's own suite" do
      # This suite always compiles with every optional dep installed, which is
      # exactly why the absent-dep configuration needs the bare-consumer CI
      # job rather than an assertion here.
      assert OptionalDeps.oauth_available?()
      assert OptionalDeps.oauth_plug!() == ConduitMcp.Plugs.OAuth
    end

    test "the JSV schema validator is compiled in" do
      assert OptionalDeps.jsv_available?()
      assert OptionalDeps.jsv!() == ConduitMcp.Client.SchemaValidator.JSV
    end

    test "jsv!/1 raises naming :jsv when the module is absent" do
      error =
        assert_raise OptionalDependencyError, fn ->
          OptionalDeps.jsv!(ConduitMcp.Client.SchemaValidator.NoSuchValidator)
        end

      assert error.deps == [{:jsv, "~> 0.28"}]
    end

    # idna is not declared in mix.exs (it would bind every consumer that has
    # idna in its tree for another package), so `jsv!/0` is the floor.
    test "the idna floor accepts 8.0.0 and later, as a charlist or a string" do
      assert OptionalDeps.idna_floor!(~c"8.0.0") == :ok
      assert OptionalDeps.idna_floor!("8.1.2") == :ok
      assert OptionalDeps.idna_floor!(Application.spec(:idna, :vsn)) == :ok
    end

    test "the idna floor rejects an older idna, naming the option and the fix" do
      for vsn <- [~c"6.1.1", ~c"7.1.0"] do
        error = assert_raise ArgumentError, fn -> OptionalDeps.idna_floor!(vsn) end

        assert error.message =~ ":validate"
        assert error.message =~ "this build has idna #{vsn}"
        assert error.message =~ ~s({:idna, "~> 8.0"})
        assert error.message =~ "EEF-CVE-2026-117678"
      end
    end

    test "the idna floor does not guess when the application is absent" do
      assert OptionalDeps.idna_floor!(nil) == :ok
    end

    test "the error a missing :jsv raises names the dependency and the option" do
      message =
        OptionalDependencyError.exception(
          feature: "Client JSON Schema validation (the :validate option)",
          module: ConduitMcp.Client.SchemaValidator.JSV,
          deps: [{:jsv, "~> 0.26"}]
        )
        |> Exception.message()

      assert message =~ ":validate option"
      assert message =~ ~s({:jsv, "~> 0.26"})
    end
  end
end
