if Code.ensure_loaded?(Req) do
  defmodule GitStore.LFS.Transfer.Req do
    @moduledoc """
    The default `GitStore.LFS.Transfer`, on `Req` (an optional dependency of
    git_store). `config` is a keyword list of `Req` options, merged into every
    request (`connect_options`, `receive_timeout`...).
    """
    @behaviour GitStore.LFS.Transfer

    @media "application/vnd.git-lfs+json"

    @impl GitStore.LFS.Transfer
    def batch(config, url, operation, objects, headers) do
      body = JSON.encode!(%{operation: operation, transfers: ["basic"], objects: objects})

      request =
        [
          url: url,
          headers: [{"accept", @media}, {"content-type", @media} | parse_headers(headers)],
          body: body,
          decode_body: false,
          retry: false
        ]
        |> Keyword.merge(config)

      case Req.post(request) do
        {:ok, %Req.Response{status: 200, body: body}} ->
          {:ok, body |> JSON.decode!() |> Map.get("objects", [])}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:http, status, message(body)}}

        {:error, exception} ->
          {:error, {:network, Exception.message(exception)}}
      end
    end

    @impl GitStore.LFS.Transfer
    def upload(config, action, source) do
      %File.Stat{size: size} = File.stat!(source)

      request =
        [
          url: action["href"],
          headers: [
            {"content-type", "application/octet-stream"},
            {"content-length", Integer.to_string(size)} | action_headers(action)
          ],
          body: File.stream!(source, 64 * 1024),
          decode_body: false,
          retry: false
        ]
        |> Keyword.merge(config)

      case Req.put(request) do
        {:ok, %Req.Response{status: status}} when status in 200..299 ->
          :ok

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:http, status, message(body)}}

        {:error, exception} ->
          {:error, {:network, Exception.message(exception)}}
      end
    end

    @impl GitStore.LFS.Transfer
    def download(config, action, dest) do
      request =
        [
          url: action["href"],
          headers: action_headers(action),
          into: File.stream!(dest),
          decode_body: false,
          retry: false
        ]
        |> Keyword.merge(config)

      case Req.get(request) do
        {:ok, %Req.Response{status: 200}} -> :ok
        {:ok, %Req.Response{status: status}} -> {:error, {:http, status, nil}}
        {:error, exception} -> {:error, {:network, Exception.message(exception)}}
      end
    end

    defp action_headers(action),
      do: for({name, value} <- Map.get(action, "header", %{}), do: {String.downcase(name), value})

    # git's "Name: value" headers.
    defp parse_headers(headers) do
      for header <- headers,
          [name, value] = String.split(header, ":", parts: 2),
          do: {String.downcase(String.trim(name)), String.trim(value)}
    end

    defp message(body) when is_binary(body) do
      case JSON.decode(body) do
        {:ok, %{"message" => message}} -> message
        _other -> nil
      end
    end

    defp message(_body), do: nil
  end
end
