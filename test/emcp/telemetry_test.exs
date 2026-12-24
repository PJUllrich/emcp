defmodule EMCP.TelemetryTest do
  # Telemetry handlers are global, so concurrent tests would see each other's events.
  use ExUnit.Case, async: false

  defmodule FailingTool do
    @behaviour EMCP.Tool

    @impl EMCP.Tool
    def name, do: "failing"

    @impl EMCP.Tool
    def description, do: "Returns a tool error"

    @impl EMCP.Tool
    def input_schema, do: %{type: :object, properties: %{}, required: []}

    @impl EMCP.Tool
    def call(_conn, %{"kind" => "not_found"}), do: EMCP.Tool.error("nope", :not_found)
    def call(_conn, _args), do: EMCP.Tool.error("nope")
  end

  defmodule CrashingResource do
    @behaviour EMCP.Resource

    @impl EMCP.Resource
    def uri, do: "file:///crash"

    @impl EMCP.Resource
    def name, do: "crash"

    @impl EMCP.Resource
    def description, do: "Raises when read"

    @impl EMCP.Resource
    def mime_type, do: "text/plain"

    @impl EMCP.Resource
    def read(_conn), do: raise("boom")
  end

  defmodule DecliningTemplate do
    @behaviour EMCP.ResourceTemplate

    @impl EMCP.ResourceTemplate
    def uri_template, do: "file:///declined/{id}"

    @impl EMCP.ResourceTemplate
    def name, do: "declining"

    @impl EMCP.ResourceTemplate
    def description, do: "Never handles a URI"

    @impl EMCP.ResourceTemplate
    def mime_type, do: "text/plain"

    @impl EMCP.ResourceTemplate
    def read(_conn, _uri), do: {:error, "Resource not found"}
  end

  setup do
    server =
      EMCP.Server.new(
        name: "telemetry-test",
        version: "1.0",
        tools: [EMCP.Tools.Echo, FailingTool],
        prompts: [EMCP.Prompts.CodeReview],
        resources: [EMCP.Resources.TestFile, CrashingResource],
        resource_templates: [DecliningTemplate, EMCP.ResourceTemplates.UserProfile]
      )

    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:emcp, :request, :start],
        [:emcp, :request, :stop],
        [:emcp, :request, :exception]
      ])

    on_exit(fn -> :telemetry.detach(ref) end)

    {:ok, server: server, ref: ref}
  end

  defp request(server, method, params, conn \\ nil) do
    EMCP.Server.handle_message(server, conn, %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => params
    })
  end

  defp stop_metadata(ref) do
    assert_received {[:emcp, :request, :stop], ^ref, %{duration: duration}, metadata}
    assert is_integer(duration)
    refute_received {[:emcp, :request, :stop], ^ref, _measurements, _metadata}

    Map.delete(metadata, :telemetry_span_context)
  end

  test "emits start and stop with the server, method and conn", %{server: server, ref: ref} do
    conn = %Plug.Conn{assigns: %{user: "alice"}}
    assert %{"result" => %{}} = request(server, "ping", %{}, conn)

    expected = %{server: "telemetry-test", method: "ping", conn: conn}

    assert_received {[:emcp, :request, :start], ^ref, _measurements, start_metadata}
    assert Map.delete(start_metadata, :telemetry_span_context) == expected
    assert stop_metadata(ref) == Map.put(expected, :status, :ok)
  end

  describe "resources/read" do
    test "names a static resource by URI", %{server: server, ref: ref} do
      request(server, "resources/read", %{"uri" => "file:///test/hello.txt"})

      assert_received {[:emcp, :request, :start], ^ref, _, %{resource: "file:///test/hello.txt"}}

      metadata = stop_metadata(ref)
      assert %{status: :ok, resource: "file:///test/hello.txt"} = metadata
      refute Map.has_key?(metadata, :resource_template)
    end

    test "names the template that answered, not the ones tried before it", %{
      server: server,
      ref: ref
    } do
      request(server, "resources/read", %{"uri" => "file:///users/42/profile"})

      metadata = stop_metadata(ref)

      assert %{status: :ok, resource_template: "file:///users/{user_id}/profile"} = metadata
      refute Map.has_key?(metadata, :resource)
      refute inspect(metadata) =~ "42"
    end

    test "reports one error when nothing answers", %{server: server, ref: ref} do
      request(server, "resources/read", %{"uri" => "file:///missing"})

      metadata = stop_metadata(ref)
      assert %{status: :error, error_code: -32602} = metadata
      refute Map.has_key?(metadata, :resource)
      refute Map.has_key?(metadata, :resource_template)
    end

    test "names a resource that crashes", %{server: server, ref: ref} do
      assert_raise RuntimeError, "boom", fn ->
        request(server, "resources/read", %{"uri" => "file:///crash"})
      end

      assert_received {[:emcp, :request, :exception], ^ref, %{duration: _}, metadata}
      assert %{kind: :error, reason: %RuntimeError{}, resource: "file:///crash"} = metadata
      refute_received {[:emcp, :request, :stop], ^ref, _measurements, _metadata}
    end
  end

  describe "tools/call" do
    test "names the tool and leaves out its arguments", %{server: server, ref: ref} do
      request(server, "tools/call", %{"name" => "echo", "arguments" => %{"message" => "secret"}})

      metadata = stop_metadata(ref)
      assert %{status: :ok, tool: "echo"} = metadata
      refute inspect(metadata) =~ "secret"
    end

    test "reports a tool error without a JSON-RPC code", %{server: server, ref: ref} do
      request(server, "tools/call", %{"name" => "failing"})

      metadata = stop_metadata(ref)
      assert %{status: :error, tool: "failing"} = metadata
      refute Map.has_key?(metadata, :error_code)
      refute Map.has_key?(metadata, :error_kind)
    end

    test "reports a tool's error kind without sending it to the client", %{
      server: server,
      ref: ref
    } do
      response =
        request(server, "tools/call", %{
          "name" => "failing",
          "arguments" => %{"kind" => "not_found"}
        })

      assert response["result"] == EMCP.Tool.error("nope")
      assert %{status: :error, tool: "failing", error_kind: :not_found} = stop_metadata(ref)
    end

    test "names a tool that rejects its arguments", %{server: server, ref: ref} do
      request(server, "tools/call", %{"name" => "echo", "arguments" => %{}})

      assert %{status: :error, error_code: -32602, tool: "echo"} = stop_metadata(ref)
    end

    test "leaves out the name of an unknown tool", %{server: server, ref: ref} do
      request(server, "tools/call", %{"name" => "nonexistent"})

      metadata = stop_metadata(ref)
      assert %{status: :error, error_code: -32602} = metadata
      refute Map.has_key?(metadata, :tool)
    end
  end

  test "names the prompt", %{server: server, ref: ref} do
    request(server, "prompts/get", %{"name" => "code_review", "arguments" => %{"code" => "x"}})

    assert %{status: :ok, prompt: "code_review"} = stop_metadata(ref)
  end

  test "reports an unknown method", %{server: server, ref: ref} do
    request(server, "nope", %{})

    assert %{method: "nope", status: :error, error_code: -32601} = stop_metadata(ref)
  end
end
